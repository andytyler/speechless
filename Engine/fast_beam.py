"""Incremental, per-utterance beam search for FLARE's CPU Transformer decoder."""
import math

import torch
import torch.nn.functional as F

from flare.small_decoder import BOS, PAD, EOS, UNK, detokenise


def _heads(x, heads):
    b, length, dim = x.shape
    return x.view(b, length, heads, dim // heads).transpose(1, 2)


def _kv(attn, x):
    return _heads(attn.k_proj(x), attn.heads), _heads(attn.v_proj(x), attn.heads)


def _attend(attn, x, kv):
    q = _heads(attn.q_proj(x), attn.heads)
    # This query is the latest token. Every cached key precedes or equals
    # that token, so an additional triangular mask would hide valid history.
    k, v = (a.expand(q.shape[0], -1, -1, -1) for a in kv)
    y = F.scaled_dot_product_attention(q, k, v)
    return attn.out_proj(y.transpose(1, 2).reshape_as(x))


@torch.inference_mode()
def decode(model, enc, cancelled, beam=10) -> str:
    """Return the best finished transcript, or an empty string on cancellation."""
    if cancelled() or enc.shape[1] == 0:
        return ""
    d = model.decoder
    weight = d.embed_tokens.weight
    enc = enc.to(device=weight.device, dtype=weight.dtype)
    # Each layer sees the same video for every beam and every token.
    cross = [_kv(layer.encoder_attn, enc) for layer in d.layers]
    cache = [None] * len(d.layers)
    tokens = torch.tensor([EOS], dtype=torch.long)
    scores = torch.zeros(1)
    paths = [[]]
    finished = []
    limit = min(110, enc.shape[1] // 3 + 8)
    for step in range(1, limit + 1):
        if cancelled():
            return ""
        x = d.embed_tokens(tokens[:, None]) + d.positions[step + PAD].to(weight.dtype)
        for i, layer in enumerate(d.layers):
            norm = layer.self_attn_layer_norm(x)
            kv = _kv(layer.self_attn, norm)
            if cache[i] is not None:
                kv = tuple(torch.cat((old, new), dim=2) for old, new in zip(cache[i], kv))
            cache[i] = kv
            x = x + _attend(layer.self_attn, norm, kv)
            x = x + _attend(layer.encoder_attn, layer.encoder_attn_layer_norm(x), cross[i])
            x = x + layer.fc2(F.relu(layer.fc1(layer.final_layer_norm(x))))

        logits = F.linear(d.layer_norm(x)[:, 0], weight).float()
        logp = F.log_softmax(logits, dim=-1)
        logp[:, [BOS, PAD, UNK]] = -math.inf
        if step == limit:
            logp[:, :EOS] = -math.inf
            logp[:, EOS + 1:] = -math.inf
        candidates = (scores[:, None] + logp).flatten()
        values, positions = candidates.topk(min(2 * beam, candidates.numel()))
        parents, ids, totals = [], [], []
        for score, pos in zip(values.tolist(), positions.tolist()):
            parent, token = divmod(pos, logp.shape[1])
            if token == EOS:
                finished.append((score / step, paths[parent]))
            else:
                parents.append(parent)
                ids.append(token)
                totals.append(score)
            if len(parents) == beam:
                break
        if len(finished) >= beam or not parents:
            break

        # A prefix can spawn multiple children. Reorder the self-attention
        # history by the chosen parent indices before appending new tokens.
        order = torch.tensor(parents)
        cache = [tuple(a.index_select(0, order) for a in kv) for kv in cache]
        paths = [paths[parent] + [token] for parent, token in zip(parents, ids)]
        tokens = torch.tensor(ids)
        scores = torch.tensor(totals)
    if cancelled():
        return ""
    best = max(finished, key=lambda item: item[0])[1] if finished else paths[0]
    return detokenise(best, model.symbols)

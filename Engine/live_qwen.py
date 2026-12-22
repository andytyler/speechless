"""Optional, fully offline FLARE-LLM. Keep the adapter in RAM, never save a frame."""
from pathlib import Path
import time
import torch
from safetensors.torch import load_file
from transformers import AutoModelForCausalLM, AutoTokenizer
from flare.llm_decoder import make_projection, lora_pairs, PROMPT, EOS_ID, LORA_SCALE


BEAM_WIDTH = 12
TEMPERATURE = 1.2


class Refiner:
    @torch.inference_mode()
    def __init__(self):
        if not torch.backends.mps.is_available():
            raise RuntimeError("The Apple GPU is unavailable")
        base = Path(Path("qdir").read_text().strip())
        if not (base / "model.safetensors.index.json").is_file():
            raise FileNotFoundError("The local Qwen weights are unavailable")
        self.tok = AutoTokenizer.from_pretrained(base, local_files_only=True)
        adapter = load_file("flare-llm-large/adapter.safetensors")
        self.proj = make_projection()
        self.proj.load_state_dict({k[11:]: v for k, v in adapter.items() if k.startswith("projection.")})
        self.proj.eval()
        pairs = lora_pairs({k[5:]: v for k, v in adapter.items() if k.startswith("lora.")})
        net = AutoModelForCausalLM.from_pretrained(
            base, local_files_only=True, torch_dtype=torch.bfloat16, use_safetensors=True,
            low_cpu_mem_usage=True, max_position_embeddings=1024, attn_implementation="eager")
        net.eval()
        modules = dict(net.named_modules())
        if len(pairs) != 197:
            raise ValueError("Incompatible Qwen adapter")
        for name, (left, right) in pairs.items():
            for i in range(0, right.shape[0], 4096):
                view = modules[name].weight[i:i+4096]
                view.copy_(torch.addmm(view.float(), right[i:i+4096].float(),
                                        left.float(), alpha=LORA_SCALE).to(view.dtype))
        self.net = net.to("mps")
        self.embed = self.net.get_input_embeddings()
        self.before = self.embed(torch.tensor(self.tok.encode("A"), device="mps"))
        self.after = self.embed(torch.tensor(self.tok.encode(PROMPT) + [EOS_ID], device="mps"))
        torch.mps.synchronize()

    @torch.inference_mode()
    def decode(self, enc, cancelled):
        """Score competing transcripts and normalise completed scores by length."""
        # Keep the fast CPU fallback available for difficult or stalled phrases.
        # The caller can also stop us earlier, including during a session reset.
        deadline = time.monotonic() + min(9., 4.5 + len(enc[0]) * .012)
        if cancelled():
            return ""
        visual = self.proj(enc)[0].to(device="mps", dtype=torch.bfloat16)
        x = torch.cat((self.before, visual, self.after))[None]
        cache = None
        hypotheses = [[]]
        scores = torch.zeros(1)
        finished = []
        for step in range(1, min(96, len(visual) // 3 + 8) + 1):
            if cancelled():
                return ""
            if time.monotonic() >= deadline:
                break
            batch = self.net.model(inputs_embeds=x, past_key_values=cache, use_cache=True,
                                   return_dict=True)
            logits = self.net.lm_head(batch.last_hidden_state[:, -1]).float()
            # Reduce on the GPU before transferring only a few candidates to CPU.
            logp = torch.log_softmax(logits / TEMPERATURE, dim=-1)
            width = BEAM_WIDTH - len(finished)
            values, tokens = logp.topk(width, dim=-1)
            values, tokens = values.cpu(), tokens.cpu()
            if cancelled():
                return ""
            next_scores, indices = (values + scores[:, None]).flatten().topk(width)
            parents, ids, branches, weights = [], [], [], []
            for score, pos in zip(next_scores.tolist(), indices.tolist()):
                parent, rank = divmod(pos, width)
                token = int(tokens[parent, rank])
                seq = hypotheses[parent]
                if token == EOS_ID:
                    finished.append((score / step, seq))
                    continue
                seq = seq + [token]
                if len(seq) >= 10 and seq[-5:] == seq[-10:-5]:
                    continue
                parents.append(parent)
                ids.append(token)
                branches.append(seq)
                weights.append(score)
            if not branches:
                break
            # New hypotheses inherit their parent's keys and values, including
            # the video prefix. Only the newest token needs another forward pass.
            rows = torch.tensor(parents, device="mps")
            cache = tuple(tuple(buf.index_select(0, rows) for buf in layer)
                          for layer in batch.past_key_values)
            hypotheses = branches
            scores = torch.tensor(weights)
            x = self.embed(torch.tensor(ids, device="mps")[:, None])
        if not finished or cancelled():
            return ""
        best = max(finished, key=lambda item: item[0])[1]
        return self.tok.decode(best, skip_special_tokens=True).strip()

"""Live silent dictation. stdin is a sequence of big endian UInt32-prefixed JPEGs.
0 ends a phrase, 1 clears the session.
4 finishes synchronously, 5 queues a full-phrase finish.
6 formats a caption or completed dictation (UInt32 byte count and UTF-8 JSON),
7 releases the optional punctuation model, 8 warms it after re-enabling.
The high length bit indicates a UInt64 PTS in microseconds precedes the JPEG.
Each line on stdout is a JSON event. All video and inference buffers stay in RAM.
"""
import os
import sys
import json
import struct
import time
import math
import threading
from collections import deque
from queue import Queue, Empty, Full
from pathlib import Path

os.environ["PYTORCH_ENABLE_MPS_FALLBACK"] = "1"
import cv2
import numpy as np
import torch
import flare
from fast_beam import decode
from flare.small_decoder import detokenise
from flface import FaceTracker
from flanchors import anchors
from flcrops import _transform
from punctuation import PunctuationWorker

cv2.setNumThreads(2)
clock = time.monotonic
output = threading.RLock()


def emit(event, **fields):
    with output:
        print(json.dumps(dict(event=event, **fields), allow_nan=False), flush=True)


def report_error(stage):
    # A model's exception message may contain the input or decoded words.
    # Only send a fixed operation name and the exception class to stderr.
    print(f"Speechless {stage}: {type(sys.exception()).__name__}", file=sys.stderr, flush=True)


def launch(fn):
    threading.Thread(target=fn, daemon=True).start()


def frames25(frames):
    # Resample capture times, avoiding cumulative drift from dropped frames.
    ts = np.array([f[0] for f in frames])
    i = np.searchsorted((ts[1:] + ts[:-1]) / 2, np.arange(ts[0], ts[-1]+.02, .04))
    return np.stack([frames[j][1] for j in i[:490]])


MODEL_DIR = Path(os.getenv("SPEECHLESS_ASSETS", Path(__file__).resolve().parents[1] / "FLARE"))
PREVIEW_SECONDS = .76
MIN_MOTION_SECONDS = .18


def flare_reference():
    manifest = json.loads((MODEL_DIR / "manifest.json").read_text())
    ref = np.asarray(manifest["preprocess"]["lip_reference"], dtype=np.float32)
    if (manifest.get("decoder") != "small" or ref.shape != (4, 2)
            or not np.isfinite(ref).all()):
        raise ValueError("Invalid FLARE manifest")
    return ref


class Engine:
    def __init__(self):
        self.reference = flare_reference()
        self.pending = set()
        self.text = ""
        self.live_id = None
        self.previews = Queue(maxsize=1)
        self.phrases = Queue(maxsize=3)
        self.encoding = threading.Lock()
        # A startup failure must reach the protocol before "ready". The decoder
        # stays on CPU while the face and lip streams use Metal when available.
        torch.set_num_threads(6)
        self.model = flare.load(MODEL_DIR, device="cpu")
        if torch.backends.mps.is_available():
            try:
                self.model.encoder.to("mps")
                self.model.device = "mps"
            except Exception:
                report_error("accelerated model load")
                self.model.encoder.to("cpu")
                self.model.device = "cpu"
        warm = np.zeros((25, 2, 96, 96), np.uint8)
        enc = self.encode(warm, lambda: False)
        self.decode(enc, lambda: False, beam=1)
        launch(self.preview_worker)
        launch(self.final_worker)

    @torch.inference_mode()
    def encode(self, batch, cancelled):
        # Moving devices also mutates the model. Keep it under the same lock
        # as inference so an overlapping preview cannot see half-moved layers.
        model = self.model
        with self.encoding:
            if cancelled():
                return None
            for attempt in range(2):
                try:
                    enc = model.encode(batch[:, 0], batch[:, 1]).cpu()
                    if not torch.isfinite(enc).all():
                        raise ArithmeticError("Invalid visual encoding")
                    return enc
                except Exception:
                    if attempt or model.device != "mps":
                        raise
                    report_error("accelerated visual encoding")
                    model.encoder.to("cpu")
                    model.device = "cpu"
                    if cancelled():
                        return None

    @torch.inference_mode()
    def decode(self, enc, cancelled, beam):
        if enc is None or cancelled():
            return ""
        try:
            return decode(self.model, enc, cancelled, beam=beam)
        except Exception:
            if cancelled():
                return ""
            # The same FLARE decoder can run without incremental caching.
            report_error("incremental decode")
            ids = self.model.decoder.beam_search(enc, beam=beam, max_len=min(110, enc.shape[1]//3+8))
            return detokenise(ids, self.model.symbols)

    def preview_worker(self):
        while True:
            # Do not retain a frame or draft while blocked on the next job.
            frames = enc = text = None
            key, frames = self.previews.get()
            def cancelled():
                return key != self.live_id or bool(self.pending)
            if cancelled():
                continue
            try:
                enc = self.encode(frames25(frames), cancelled)
                text = self.decode(enc, cancelled, beam=4)
                with output:
                    if not cancelled() and text and text != self.text:
                        self.text = text
                        emit("partial", id=key, text=text, model="FLARE")
            except Exception:
                report_error("preview")

    def preview(self, key, frames):
        try:
            self.previews.get_nowait()
        except Empty:
            pass
        self.previews.put_nowait((key,frames))

    def finish(self, key, frames, weak=False, quick_final=False):
        with output:
            self.live_id = None
            self.pending.add(key)
            draft, self.text = self.text, ""
            emit("pending", id=key, text=draft, model="FLARE")
            if weak or len(frames) < 5 or frames[-1][0] - frames[0][0] < .28:
                self.complete(key, "")
                return
            if not quick_final:
                try:
                    self.phrases.put_nowait((key, frames, draft))
                except Full:
                    self.complete(key, draft)
                return
        # The quick-paste client commits on "boundary". Decode the entire
        # phrase, including the tail, before the input loop sends that event.
        def cancelled():
            return key not in self.pending
        try:
            enc = self.encode(frames25(frames), cancelled)
            text = self.decode(enc, cancelled, beam=4)
        except Exception:
            report_error("quick finish")
            text = ""
        self.complete(key, text or draft)

    def complete(self, key, text):
        with output:
            if key in self.pending:
                self.pending.remove(key)
                emit("final", id=key, text=text, model="FLARE")

    def reset(self):
        with output:
            self.live_id = None
            self.text = ""
            self.pending.clear()
            for queue in [self.previews,self.phrases]:
                while not queue.empty():
                    try:
                        queue.get_nowait()
                    except Empty:
                        break

    def final_worker(self):
        while True:
            frames = fallback = enc = text = None
            key, frames, fallback = self.phrases.get()
            def cancelled():
                return key not in self.pending
            if cancelled():
                continue
            try:
                enc = self.encode(frames25(frames), cancelled)
                text = self.decode(enc, cancelled, beam=10)
                self.complete(key, text or fallback)
            except Exception:
                report_error("refinement")
                self.complete(key, fallback)


class Parallax:
    """Display-only motion from the tracker landmarks already used for lip reading."""
    def __init__(self):
        self.baseline = None
        self.x = self.y = self.energy = 0.
        self.last = self.seen = -1e6
        self.mouth = None

    def update(self, lm, now):
        dt = min(.1, max(.005, now-self.last))
        self.last = now
        if lm is None:
            # Ignore a single dropped detection, then return gently to centre.
            if now-self.seen > .09:
                decay = math.exp(-dt/.15)
                self.x *= decay
                self.y *= decay
                self.energy *= decay
                self.mouth = None
            return
        # The eye axis is stable even while forming wide vowels. Express nose
        # displacement in this local frame to separate head tilt from yaw.
        left, right = lm[33], lm[263]
        centre = (left+right)*.5
        dx, dy = map(float, right-left)
        span = max(1., math.hypot(dx,dy))
        nx, ny = map(float,lm[1]-centre)
        yaw = (nx*dx+ny*dy)/(span*span)
        pitch = (ny*dx-nx*dy)/(span*span)
        roll = dy/span
        pose = (float(centre[0]),float(centre[1]),span,yaw,pitch,roll)
        if self.baseline is None or now-self.seen > .70:
            self.baseline = pose
            self.calibrated = now
            self.mouth = None
        elif now-self.calibrated < .10:
            self.baseline = tuple(.72*a+.28*b for a,b in zip(self.baseline,pose))
        self.seen = now
        bx,by,scale,u,v,r = self.baseline
        # Incoming JPEGs are unmirrored, the preview and HUD are mirrored.
        # Use a fraction of the interocular distance so a small lean works
        # at any camera resolution and distance. Soft limits avoid hard stops.
        tx = -2.3*(pose[0]-bx)/scale - 1.05*(yaw-u) + .35*(roll-r)
        ty =  2.6*(pose[1]-by)/scale + .85*(pitch-v)
        for name, target in (("x",tx),("y",ty)):
            target = math.tanh(math.copysign(max(0.,abs(target)-.008),target))
            value = getattr(self,name)
            tau = .036 + .045*math.exp(-12*abs(target-value))
            setattr(self,name,value+(target-value)*(-math.expm1(-dt/tau)))

        aperture = math.dist(lm[13],lm[14])/span
        width = math.dist(lm[61],lm[291])/span
        movement = 0.
        if self.mouth is not None:
            a,w = self.mouth
            delta = max(abs(aperture-a), .55*abs(width-w))
            movement = max(0., delta-.005) / max(.023,dt)
        self.mouth = (aperture,width)
        target = math.tanh(max(0.,aperture-.018)*3.6 + movement*.54)
        tau = .025 if target > self.energy else .085
        self.energy += (target-self.energy)*(-math.expm1(-dt/tau))


class Capture:
    def __init__(self, engine, tracker):
        self.engine = engine
        self.tracker = tracker
        self.id = 0
        self.last_meter = -1
        self.ref = engine.reference
        self.clear()

    def clear(self, preserve_pose=False):
        if not preserve_pose:
            self.pose = Parallax()
        self.history = deque(maxlen=13)
        self.pre = deque(maxlen=22)
        self.samples = deque(maxlen=12)
        self.phrase = []
        self.last_frame = self.last_seen = self.last_motion = self.last_preview = -1e6
        self.last_meter = -1e6
        self.started = -1e6
        self.held = 0

    def finish(self, quick_final=False):
        if self.phrase:
            self.flush_tail()
            self.engine.finish(self.id, self.phrase,
                               weak=self.last_motion-self.started < MIN_MOTION_SECONDS,
                               quick_final=quick_final)
        self.clear()
        emit("face", found=False, active=False, motion=0., x=0., y=0.)

    def crop(self, frame, lm, now):
        # Produce immediate previews. Correct each crop in place when enough
        # future landmarks arrive for the centred FLARE training alignment.
        # Only 13 grayscale frames are retained, regardless of session length.
        marks=anchors(lm)
        gray=cv2.cvtColor(frame,cv2.COLOR_BGR2GRAY)
        sample=[now,self.aligned(gray,marks)]
        self.history.append((gray,marks,sample))
        n=len(self.history)
        if n>=3:
            # A completed centre frame will not change again. Near the start,
            # the reference uses a shorter, symmetric window.
            if n%2:
                i=n//2
                self.smooth(i,i)
        return sample

    def smooth(self,i,r):
        gray,marks,sample=self.history[i]
        sm=np.mean([self.history[j][1] for j in range(i-r,i+r+1)],axis=0)
        sm+=marks.mean(axis=0)-sm.mean(axis=0)
        sample[1]=self.aligned(gray,sm)

    def flush_tail(self):
        n=len(self.history)
        for i in range((n+1)//2,n-1):
            self.smooth(i,n-1-i)

    def aligned(self,y,sm):
        m = _transform(sm,self.ref)
        canvas = cv2.warpAffine(y,m,(256,256),flags=cv2.INTER_LINEAR)
        cx,cy = np.rint(np.clip(sm[3]@m[:,:2].T + m[:,2],48,208)).astype(int)
        return np.stack((canvas[cy-48:cy+48,cx-48:cx+48],
                         cv2.resize(canvas,(96,96),interpolation=cv2.INTER_AREA)))

    def motion(self, lm, now):
        span = max(1.,float(np.linalg.norm(lm[33]-lm[263])))
        opening = float(np.linalg.norm(lm[13]-lm[14])) / span
        width = float(np.linalg.norm(lm[61]-lm[291])) / span
        self.samples.append((now,opening,width))
        while self.samples[0][0]<now-.19:
            self.samples.popleft()
        if len(self.samples)<3:
            return 0.
        _,op,wi = zip(*self.samples)
        return max(max(op)-min(op), .58*(max(wi)-min(wi)))

    def frame(self, frame, now):
        if now-self.last_frame>.70:
            if self.phrase:
                self.finish()
            else:
                self.clear()
        self.last_frame = now
        lm = self.tracker.detect(frame,round(now*1000))
        found = lm is not None
        self.pose.update(lm,now)
        if found:
            if now-self.last_seen>.35:
                self.samples.clear()
                self.history.clear()
            self.last_seen = now
            mag = self.motion(lm,now)
            crop = self.crop(frame,lm,now)
            if not self.phrase:
                self.pre.append(crop)
                while self.pre[0][0]<now-.48:
                    self.pre.popleft()
                self.held = self.held+1 if mag>.032 else 0
                if self.held>=2:
                    self.id+=1
                    self.engine.live_id=self.id
                    self.phrase=list(self.pre)
                    self.last_motion=now
                    self.started=now
                    self.last_preview=now
            else:
                self.phrase.append(crop)
                if mag>.024:
                    self.last_motion=now
        else:
            self.held=0
        if self.phrase:
            weak = self.last_motion-self.started < MIN_MOTION_SECONDS
            if now-self.last_seen>.45 or now-self.last_motion>(1.45 if weak else .98) or now-self.phrase[0][0]>=17.8:
                phrase=self.phrase
                while len(phrase)>10 and phrase[-1][0]>self.last_motion+.33:
                    phrase.pop()
                self.flush_tail()
                self.engine.finish(self.id,phrase,weak)
                self.clear(preserve_pose=True)
                self.last_frame = now
            # A sequence decoder can guess a word from a near-empty window.
            # Wait for sustained motion and context, then refresh twice a second.
            elif (not weak and now-self.last_preview >= .46 and len(self.phrase) >= 10
                  and self.phrase[-1][0]-self.phrase[0][0] >= PREVIEW_SECONDS):
                self.engine.preview(self.id,list(self.phrase))
                self.last_preview=now
        # Preserve the average 30 Hz cadence across uneven camera arrivals.
        if now >= self.last_meter:
            emit("face",found=found,motion=self.pose.energy,active=bool(self.phrase),
                 x=self.pose.x,y=self.pose.y)
            self.last_meter=max(self.last_meter+1/30,now+.012)


def read_format_request(src, worker):
    header = src.read(4)
    if len(header) != 4:
        return False
    size, = struct.unpack(">I", header)
    if size > 1_048_576:
        return False
    raw = src.read(size)
    if len(raw) != size:
        return False
    try:
        request = json.loads(raw.decode("utf-8"))
    except (ValueError, RecursionError):
        return True
    if (isinstance(request, dict) and type(request.get("id")) is int
            and isinstance(request.get("text"), str)):
        worker.request(request["id"], request["text"])
    return True


def main():
    tracker=FaceTracker(MODEL_DIR / "landmarks.task")
    engine=Engine()
    cap=Capture(engine,tracker)
    punctuation=PunctuationWorker(emit, folder=MODEL_DIR, warm=os.getenv("SPEECHLESS_PUNCTUATION","1")=="1")
    emit("ready")
    replay=float(os.getenv("LIVE_REPLAY_FPS","0"))
    index=0
    origin=None
    last_time=None
    src=sys.stdin.buffer
    while True:
        # Do not keep the final JPEG, decoded frame or draft while idle.
        buf = frame = None
        header=src.read(4)
        if len(header)!=4:
            break
        size,=struct.unpack(">I",header)
        timestamp=None
        if size & 0x80000000:
            size &= 0x7fffffff
            pts=src.read(8)
            if len(pts)!=8 or not 6<=size<=8_000_000:
                break
            timestamp=struct.unpack(">Q",pts)[0]*1e-6
        if size==0:
            cap.finish()
        elif size in (4,5):
            cap.finish(quick_final=size == 4)
            emit("boundary")
        elif size==1:
            engine.reset()
            cap.clear()
            origin=None
            emit("reset")
            emit("face",found=False,active=False,motion=0.,x=0.,y=0.)
        elif timestamp is None and size==6:
            if not read_format_request(src, punctuation):
                break
        elif timestamp is None and size==7:
            punctuation.unload()
        elif timestamp is None and size==8:
            punctuation.warm()
        else:
            if not 6 <= size <= 8_000_000:
                raise ValueError("Invalid camera frame")
            buf=src.read(size)
            if len(buf)!=size:
                break
            if timestamp is None:
                now=index/replay if replay else clock()
            else:
                # Anchor each source once. Processing stalls and camera frame
                # drops cannot accelerate or stretch the sampled lip sequence.
                if origin is None:
                    origin=max(clock(),(last_time or 0.)+.04)-timestamp
                now=origin+timestamp
                if last_time is not None and now<=last_time:
                    continue
            last_time=now
            index+=1
            frame=cv2.imdecode(np.frombuffer(buf,np.uint8),cv2.IMREAD_COLOR)
            if frame is not None:
                cap.frame(frame,now)
    punctuation.close()
    # Native libraries can still be in a worker during teardown. No footage or
    # state is persisted, so exit directly after flushing the protocol.
    os._exit(0)


if __name__=="__main__":
    try:
        main()
    except BrokenPipeError:
        os._exit(0)
    except Exception:
        report_error("reader")
        emit("error",text="The local reader stopped. Check the models and restart Speechless.")
        os._exit(1)

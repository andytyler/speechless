"""Live silent dictation. stdin is a sequence of big endian UInt32-prefixed JPEGs.
0 ends a phrase, 1 clears the session, 2/3 enable/disable the optional LLM.
4 flushes the current draft, 5 requests a refined finish.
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

os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1",
                  TOKENIZERS_PARALLELISM="false", PYTORCH_ENABLE_MPS_FALLBACK="1")
import cv2
import numpy as np
import onnxruntime as ort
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


def flare_reference():
    if os.getenv("SPEECHLESS_FLARE") == "0":
        return None
    folder = Path("flare-large")
    if not all((folder / name).is_file() for name in ("encoder.safetensors", "decoder.safetensors")):
        return None
    try:
        manifest = json.loads((folder / "manifest.json").read_text())
        ref = np.asarray(manifest["preprocess"]["lip_reference"], dtype=np.float32)
        if ref.shape == (4, 2) and np.isfinite(ref).all():
            return ref
    except (OSError, ValueError, KeyError, TypeError, OverflowError):
        pass
    return None


class Engine:
    def __init__(self):
        self.reference = flare_reference()
        self.use_flare = self.reference is not None
        if not self.use_flare:
            # Eye centres, nose base and mouth centre on the 256 px CTC canvas.
            self.reference = np.array([[102, 96], [154, 96], [128, 136], [128, 158]], np.float32)
        self.pending = set()
        self.text = ""
        self.preview_source="Auto-AVSR"
        self.live_id = None
        self.previews = Queue(maxsize=1)
        self.phrases = Queue(maxsize=3)
        self.deep = Queue(maxsize=1)
        self.deep_wanted = False
        self.deep_state = "off"
        self.deep_wakeup = threading.Event()
        self.visual_loaded = threading.Event()
        self.preview_model = None
        self.encoding = threading.Lock()
        self.deep_busy = False
        opts = ort.SessionOptions()
        opts.intra_op_num_threads = 4
        opts.add_session_config_entry("session.intra_op.allow_spinning", "0")
        self.ctc = ort.InferenceSession("lip.onnx", sess_options=opts, providers=["CPUExecutionProvider"])
        self.tokens = json.loads(Path("tokens.json").read_text())
        launch(self.preview_worker)
        launch(self.final_worker)
        if self.use_flare:
            launch(self.deep_worker)

    def quick(self,frames):
        lips = frames25(frames)[:, 0, 4:92, 4:92]
        x = (lips.astype(np.float32)/255 - .421) / .165
        ids = self.ctc.run(None, {"video": x[None, None]})[0].argmax(-1)
        text = "".join(self.tokens[i] for j,i in enumerate(ids)
                       if i not in (0,len(self.tokens)-1) and (j==0 or i!=ids[j-1]))
        text = text.replace("▁"," ").strip().lower()
        return text

    def preview_worker(self):
        while True:
            # A queue read can block for the rest of the app's lifetime.
            # Release the previous job even on early exits and decode errors.
            frames = batch = enc = text = None
            key, frames = self.previews.get()
            if key != self.live_id:
                continue
            try:
                text=""
                source="Auto-AVSR"
                model=self.preview_model
                # The sequence decoder can invent a short phrase on an almost
                # empty clip. Let CTC establish the beginning before switching.
                if (model is not None and self.text and frames[-1][0]-frames[0][0]>=2.0
                        and not self.pending and not self.deep_busy):
                    try:
                        import torch
                        from fast_beam import decode
                        batch=frames25(frames)
                        with torch.inference_mode(), self.encoding:
                            if key != self.live_id:
                                continue
                            enc=model.encode(batch[:,0],batch[:,1]).cpu()
                        text=decode(model,enc,lambda:key!=self.live_id or bool(self.pending),beam=4)
                        source="FLARE"
                    except Exception:
                        self.preview_model=None
                        report_error("preview refinement")
                if not text and key==self.live_id:
                    text=self.quick(frames)
                    source="Auto-AVSR"
                with output:
                    if key == self.live_id and text and text != self.text:
                        self.text = text
                        self.preview_source=source
                        emit("partial", id=key, text=text, model=source)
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
            emit("pending", id=key, text=self.text, model=self.preview_source)
            if weak and not self.text:
                self.complete(key,"","Auto-AVSR")
                return
            if quick_final:
                self.complete(key,self.text,"Auto-AVSR")
            else:
                try:
                    self.phrases.put_nowait((key,frames,self.text))
                except Full:
                    self.complete(key,self.text,self.preview_source)
            self.text = ""
            self.preview_source="Auto-AVSR"

    def complete(self, key, text, model):
        with output:
            if key in self.pending:
                self.pending.remove(key)
                emit("final", id=key, text=text, model=model)

    def reset(self):
        with output:
            self.live_id = None
            self.text = ""
            self.preview_source="Auto-AVSR"
            self.pending.clear()
            for queue in [self.previews,self.phrases]:
                while not queue.empty():
                    try:
                        queue.get_nowait()
                    except Empty:
                        break
            self.discard_deep()

    def discard_deep(self):
        # Caller holds output. An in-flight decoder owns its own completion.
        try:
            self.deep.get_nowait()[2].set()
        except Empty:
            return
        self.deep_busy = False

    def final_worker(self):
        if not self.use_flare:
            self.visual_loaded.set()
            return self.ctc_final_worker()
        try:
            import torch
            import flare
            from flare.small_decoder import detokenise
            torch.set_num_threads(6)
            model = flare.load("flare-large", device="cpu")
            # The visual streams parallelise well on Apple Silicon. Keep the
            # small token decoder on CPU, independent of the optional Qwen pass.
            if torch.backends.mps.is_available():
                try:
                    model.encoder.to("mps")
                    model.device="mps"
                    with torch.inference_mode():
                        warm=np.zeros((25,96,96),np.uint8)
                        model.encode(warm,warm).cpu()
                except Exception:
                    report_error("accelerated model load")
                    model.encoder.to("cpu")
                    model.device="cpu"
        except Exception:
            report_error("model load")
            self.use_flare = False
            model = None
            emit("status", text="Refinement unavailable. Using quick captions.")
        finally:
            self.visual_loaded.set()
        if model is None:
            return self.ctc_final_worker()
        if model.device == "mps":
            self.preview_model=model
        while True:
            frames = fallback = batch = enc = ids = text = None
            key, frames, fallback = self.phrases.get()
            if key not in self.pending:
                continue
            try:
                if len(frames)<5:
                    self.complete(key,fallback,"Auto-AVSR")
                    continue
                batch = frames25(frames)
                if len(batch)<8:
                    self.complete(key,fallback,"Auto-AVSR")
                    continue
                with torch.inference_mode():
                    if key not in self.pending:
                        continue
                    try:
                        with self.encoding:
                            enc = model.encode(batch[:,0],batch[:,1]).cpu()
                        if not torch.isfinite(enc).all():
                            raise ArithmeticError("Invalid visual encoding")
                    except Exception:
                        if model.device == "cpu":
                            raise
                        self.preview_model=None
                        model.encoder.to("cpu")
                        model.device="cpu"
                        enc = model.encode(batch[:,0],batch[:,1])
                    finished=None
                    with output:
                        if key not in self.pending:
                            continue
                        if self.deep_wanted and self.deep_state=="ready" and not self.deep_busy:
                            self.deep_busy=True
                            finished=threading.Event()
                            deadline=clock()+min(9.2,4.7+len(batch)*.012)
                            self.deep.put_nowait((key,enc,finished))
                    try:
                        from fast_beam import decode
                        text=decode(model,enc,lambda:key not in self.pending,beam=10)
                    except Exception:
                        if key not in self.pending:
                            continue
                        ids=model.decoder.beam_search(enc,beam=10,max_len=min(110,len(batch)//3+8))
                        text=detokenise(ids,model.symbols)
                    # Both decoders run concurrently. Only one result may commit.
                    if finished is not None:
                        while key in self.pending and self.deep_wanted and clock()<deadline:
                            if finished.wait(.05):
                                break
                    self.complete(key,text or fallback,"FLARE" if text else "Auto-AVSR")
            except Exception:
                report_error("refinement")
                self.complete(key,fallback,"Auto-AVSR")

    def ctc_final_worker(self):
        # Include the last frames even if the last preview predates the pause.
        while True:
            frames = fallback = text = None
            key, frames, fallback = self.phrases.get()
            if key not in self.pending:
                continue
            try:
                text = self.quick(frames) if len(frames) >= 8 else ""
            except Exception:
                report_error("final caption")
                text = ""
            self.complete(key, text or fallback, "Auto-AVSR")

    def set_deep(self, enabled):
        with output:
            if not self.use_flare:
                self.deep_wanted = False
                self.deep_state = "off"
                emit("llm", text="off")
                return
            self.deep_wanted = enabled
            self.deep_state = "loading" if enabled else "off"
            emit("llm",text=self.deep_state)
            self.deep_wakeup.set()

    def deep_worker(self):
        model = None
        while True:
            # Transformers temporarily changes module initialisation globally.
            # Finish constructing FLARE before loading Qwen in another thread.
            self.visual_loaded.wait()
            if not self.use_flare:
                self.set_deep(False)
                return
            self.deep_wakeup.wait()
            self.deep_wakeup.clear()
            if not self.deep_wanted:
                model = None
                # Release any job queued as the model was switched off.
                with output:
                    self.discard_deep()
                continue
            try:
                if model is None:
                    from live_qwen import Refiner
                    model = Refiner()
                with output:
                    if not self.deep_wanted:
                        model = None
                        continue
                    self.deep_state = "ready"
                    emit("llm", text="ready")
                while self.deep_wanted and not self.deep_wakeup.is_set():
                    try:
                        key,enc,done = self.deep.get(timeout=.2)
                    except Empty:
                        continue
                    try:
                        text = model.decode(enc,lambda: not self.deep_wanted or key not in self.pending)
                        if text and self.deep_wanted:
                            self.complete(key,text,"FLARE-LLM")
                    finally:
                        enc = text = None
                        done.set()
                        self.deep_busy = False
            except Exception:
                report_error("language model")
                model = None
                with output:
                    self.deep_state = "failed"
                    self.deep_wanted = False
                    emit("llm",text="failed")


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
            if not quick_final:
                self.flush_tail()
            self.engine.finish(self.id,self.phrase,quick_final=quick_final)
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
            weak = self.last_motion-self.started < .25
            if now-self.last_seen>.45 or now-self.last_motion>(1.45 if weak else .98) or now-self.phrase[0][0]>=17.8:
                phrase=self.phrase
                while len(phrase)>10 and phrase[-1][0]>self.last_motion+.33:
                    phrase.pop()
                self.flush_tail()
                self.engine.finish(self.id,phrase,weak)
                self.clear(preserve_pose=True)
                self.last_frame = now
            elif now-self.last_preview>=.46 and len(self.phrase)>=10:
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
    tracker=FaceTracker(Path("landmarks.task"))
    engine=Engine()
    cap=Capture(engine,tracker)
    punctuation=PunctuationWorker(emit, warm=os.getenv("SPEECHLESS_PUNCTUATION")=="1")
    emit("ready")
    replay=float(os.getenv("LIVE_REPLAY_FPS","0"))
    index=0
    origin=None
    last_time=None
    src=sys.stdin.buffer
    while True:
        # Do not keep the final JPEG, decoded frame or draft while idle.
        buf = frame = fresh = None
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
            # Flush through the last camera frame, even between scheduled updates.
            quick_final=False
            if cap.phrase:
                if cap.last_motion-cap.started < .18 and not engine.text:
                    cap.phrase=[]
                    engine.live_id=None
                elif size==4 and len(cap.phrase)>=8:
                    try:
                        if not engine.use_flare:
                            cap.flush_tail()
                        fresh=engine.quick(cap.phrase)
                        with output:
                            engine.live_id=None
                            if fresh:
                                engine.text=fresh
                                engine.preview_source="Auto-AVSR"
                                quick_final=not engine.use_flare
                    except Exception:
                        report_error("quick finish")
            cap.finish(quick_final=quick_final)
            emit("boundary")
        elif size==1:
            engine.reset()
            cap.clear()
            origin=None
            emit("reset")
            emit("face",found=False,active=False,motion=0.,x=0.,y=0.)
        elif size in (2,3):
            engine.set_deep(size==2)
        elif timestamp is None and size==6:
            if not read_format_request(src, punctuation):
                break
        elif timestamp is None and size==7:
            punctuation.unload()
        elif timestamp is None and size==8:
            punctuation.warm()
        else:
            if size>8_000_000:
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

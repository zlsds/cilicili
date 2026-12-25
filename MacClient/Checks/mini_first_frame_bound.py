#!/usr/bin/env python3
"""Bounded local FFmpeg decode-to-first-frame baseline; never a Cilicili/MPV TTFF claim.
No remote media, GUI, audio output, user login, or purging OS caches. Single slot.
"""
import argparse, hashlib, json, math, os, platform, selectors, shutil, subprocess, time
from pathlib import Path

W, H, FPS = 640, 360, 30

def run(args):
    return subprocess.run(args, check=True, capture_output=True, text=True, timeout=30)

def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()

def percentile(values, p):
    if not values: return None
    return round(sorted(values)[max(0,math.ceil(len(values)*p)-1)],3)

def first_frame(ffmpeg, path, backend):
    cmd=[ffmpeg,'-nostdin','-hide_banner','-loglevel','verbose','-threads','1']
    if backend=='videotoolbox': cmd+=['-hwaccel','videotoolbox']
    cmd+=['-i',str(path),'-map','0:v:0','-an','-frames:v','1','-threads','1','-pix_fmt','yuv420p','-f','framehash','-hash','sha256','pipe:1']
    start=time.monotonic_ns(); stamp=None; digest=None; lines=[]; stderr=[]
    with subprocess.Popen(cmd,stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as proc:
        sel=selectors.DefaultSelector(); sel.register(proc.stdout,selectors.EVENT_READ,'out');sel.register(proc.stderr,selectors.EVENT_READ,'err')
        pending=b'';deadline=time.monotonic()+8
        try:
            while sel.get_map() and time.monotonic()<deadline:
                events=sel.select(max(0,deadline-time.monotonic()))
                if not events: break
                for key,_ in events:
                    data=os.read(key.fileobj.fileno(),65536)
                    if not data: sel.unregister(key.fileobj);continue
                    if key.data=='err': stderr.append(data);continue
                    pending+=data
                    while b'\n' in pending:
                        line,pending=pending.split(b'\n',1);lines.append(line)
                        if not line.startswith(b'#') and len(line.split(b','))>=6 and stamp is None:
                            digest=line.rsplit(b',',1)[-1].strip().decode('ascii',errors='replace');stamp=time.monotonic_ns()
            if proc.poll() is None: proc.kill()
            status=proc.wait(timeout=2)
        finally:sel.close()
    log=b''.join(stderr).decode(errors='replace').lower()
    # FFmpeg verbose format-selection evidence; do not silently count a software fallback as VT.
    vt_evidence=any(x in log for x in ('videotoolbox_vld','videotoolbox hwaccel','videotoolbox frame','videotoolbox decoder','using hardware decoding'))
    valid=stamp is not None and status==0 and (backend!='videotoolbox' or vt_evidence)
    return {'elapsed_ms':round((stamp-start)/1e6,3) if stamp else None,'outcome':'success' if valid else ('backend_unconfirmed' if stamp and status==0 else 'failure'),
            'exit_status':status,'frame_sha256':digest,'vt_evidence':vt_evidence,
            'backend_log': [line[:180] for line in log.splitlines() if 'videotoolbox' in line][:6]}

def main():
    parser=argparse.ArgumentParser();parser.add_argument('--dir',type=Path,required=True);parser.add_argument('--reps',type=int,default=10);args=parser.parse_args()
    if not 2<=args.reps<=20:parser.error('2..20 bounded repetitions')
    ffmpeg=shutil.which('ffmpeg');ffprobe=shutil.which('ffprobe')
    if not ffmpeg or not ffprobe:parser.error('existing ffmpeg and ffprobe required, no install')
    root=args.dir.resolve();root.mkdir(parents=True,exist_ok=True)
    fixtures={};rounds=[]
    for codec,enc,opts in [('h264','libx264',['-preset','ultrafast','-g','30','-bf','0']),('hevc','libx265',['-preset','ultrafast','-x265-params','pools=1:frame-threads=1:log-level=error:keyint=30:min-keyint=30:bframes=0'])]:
        path=root/(codec+'_360p_local_fixture.mp4')
        run([ffmpeg,'-nostdin','-y','-hide_banner','-loglevel','error','-f','lavfi','-i',f'testsrc2=size={W}x{H}:rate={FPS}:duration=1.5','-c:v',enc,'-threads','1','-pix_fmt','yuv420p','-an',*opts,'-movflags','+faststart',str(path)])
        meta=json.loads(run([ffprobe,'-v','error','-select_streams','v:0','-show_entries','stream=codec_name,width,height,r_frame_rate,pix_fmt,bit_rate','-of','json',str(path)]).stdout)['streams'][0]
        fixtures[codec]={'filename':path.name,'bytes':path.stat().st_size,'sha256':sha(path),'stream':meta}
    # Isolated non-musical 440 Hz test signal for the native runner; it is never output to speakers.
    audio=root/'synthetic_test_signal.m4a'
    run([ffmpeg,'-nostdin','-y','-hide_banner','-loglevel','error','-f','lavfi','-i','sine=frequency=440:sample_rate=48000:duration=1.5','-c:a','aac','-b:a','64k','-ac','2','-movflags','+faststart',str(audio)])
    # Alternate software/VT order within fixed local codec. First invocation per pair is
    # separately reported; file was just created, so this is NOT a cache-cold assertion.
    for codec,meta in fixtures.items():
        path=root/meta['filename']
        for repetition in range(args.reps):
            for backend in (('software','videotoolbox') if repetition%2==0 else ('videotoolbox','software')):
                result=first_frame(ffmpeg,path,backend)
                rounds.append(dict(codec=codec,backend=backend,iteration=repetition+1,**result))
    summary=[]
    for codec in fixtures:
        for backend in ('software','videotoolbox'):
            rows=[x for x in rounds if x['codec']==codec and x['backend']==backend]; warm=[x['elapsed_ms'] for x in rows[1:] if x['outcome']=='success']
            summary.append(dict(codec=codec,backend=backend,first_invocation=rows[0],repeat_total=len(rows)-1,repeat_success=len(warm),p50_ms=percentile(warm,.5),p95_ms=percentile(warm,.95),failures=sum(x['outcome']!='success' for x in rows)))
    report={'schema':1,'metric':'new FFmpeg process start to first complete decoded frame hash over pipe, includes spawn/demux/decode/output; NOT libmpv, network, audible, display or mobile TTFF','host':platform.machine(),'ffmpeg':run([ffmpeg,'-version']).stdout.splitlines()[0],'fixture':fixtures,'audio_fixture':{'filename':audio.name,'bytes':audio.stat().st_size,'sha256':sha(audio)},'reps':args.reps,'summary':summary,'runs':rounds}
    (root/'baseline.json').write_text(json.dumps(report,ensure_ascii=False,indent=2));print(json.dumps({'metric':report['metric'],'fixtures':fixtures,'summary':summary},ensure_ascii=False,indent=2))
if __name__=='__main__':main()

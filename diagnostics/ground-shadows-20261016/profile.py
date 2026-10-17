from pathlib import Path
import os,json,subprocess,time,sys,re,hashlib
R=Path('/Users/targus/Projects/Quake_IoS_Phase9_Fork');B=R/'build/ground-shadows-20261016'
mode=sys.argv[1]
d=json.loads((B/'frames/dm0_pickup_rt_s1_v2/manifest.json').read_text())
env={k:v for k,v in d['environment'].items() if not k.startswith('Q3_CAPTURE')}
cmd=env['Q3_LAUNCH_COMMAND'].replace('set r_rt_entity_shadows 1','set r_rt_entity_shadows '+('0' if mode in ('off','baseline') else '1')).replace('set r_metal_frame_diag 2','set r_metal_frame_diag 0').replace('set r_rt_perf_hud 0','set r_rt_perf_hud 1')
cmd=cmd.split('; viewpos; echo Q3_DIAG_VIEW_READY')[0]+';fixedtime 0;com_maxfps 120;com_maxfpsUnfocused 120;echo PROFILE_READY'
env.update(Q3_LAUNCH_COMMAND=cmd,MTL_DEBUG_LAYER='0',MTL_SHADER_VALIDATION='0',Q3_PERF_RAW_TIMESTAMPS='1',Q3_METAL4_TIMING='1')
exe=Path(d['executable']) if mode!='baseline' else B/'baseline.app/Contents/MacOS/Q3_RT'
out=B/('profile-'+mode);out.mkdir(exist_ok=True)
with (out/'run.log').open('w') as log:
 p=subprocess.Popen([str(exe),'-ApplePersistenceIgnoreState','YES'],cwd=R,env=dict(os.environ,**env),stdout=log,stderr=subprocess.STDOUT)
 start=time.monotonic();ready=None
 while time.monotonic()-start<90:
  t=(out/'run.log').read_text(errors='replace')
  if '\nPROFILE_READY\n' in t and ready is None:ready=time.monotonic()
  if ready and time.monotonic()-ready>=25:break
  if p.poll() is not None:break
  time.sleep(.5)
 p.terminate();p.wait(timeout=10)
(out/'manifest.json').write_text(json.dumps(dict(pid=p.pid,environment=env,executable=str(exe),sha256=hashlib.sha256(exe.read_bytes()).hexdigest(),ready=ready is not None,duration=time.monotonic()-start),indent=2))
print(mode,'ready',ready is not None,'seconds',time.monotonic()-start,flush=True)

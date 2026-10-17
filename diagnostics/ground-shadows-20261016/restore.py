from pathlib import Path
import os,json,subprocess,time,hashlib
R=Path('/Users/targus/Projects/Quake_IoS_Phase9_Fork');B=R/'build/ground-shadows-20261016'
prev=json.loads((R/'build/dm2-door-material-20261016/play-final.json').read_text());env=prev['environment']
cmd='set r_pbrMaterials 1;set r_rt_trace_scale 1;set r_rt_taa 0;set r_rt_denoise 1;set r_rt_denoise_metalfx4 1;set r_rt_entities 0;set r_rt_entity_shadows 1;set r_rt_reflections 1;set r_rt_entity_reflections 1;set r_pbr_displacement_factor 1;set r_pbr_parallax_scale .02;set r_rt_normal_scale 1;set r_rt_gi 1;set r_rt_debug_view 0;set r_rt_debug_gbuffer 0;set r_rt_perf_hud 0;set r_metal_frame_diag 0;cg_shadows 0;developer 0;con_notifytime 0;cg_draw2D 1;cg_drawGun 1;cg_drawFPS 1;cg_fov 90;sensitivity 0;in_joystick 0;fixedtime 50;timescale 1;devmap q3dm0;wait 20;setviewpos -676.311279 486.981934 24.125 -142.245483;cl_pitchspeed 159.4555664;+lookdown;wait 10;-lookdown;-scores;-attack;fixedtime 0;cl_pitchspeed 120;sensitivity 1;in_joystick 1;com_maxfps 120;com_maxfpsUnfocused 120;echo GROUND_SHADOWS_READY'
assert len(cmd.encode())<1022
env.update(Q3_LAUNCH_COMMAND=cmd,Q3_PERF_RAW_TIMESTAMPS='0',Q3_METAL4_TIMING='0',MTL_DEBUG_LAYER='0',MTL_SHADER_VALIDATION='0')
exe=Path(prev['binary']);log=(B/'play-final.log').open('w');proc=subprocess.Popen([str(exe),'-ApplePersistenceIgnoreState','YES'],cwd=R,env=dict(os.environ,**env),stdout=log,stderr=subprocess.STDOUT,start_new_session=True)
(R/'build/local-catalyst/app.pid').write_text(str(proc.pid)+'\n');(B/'play-final.json').write_text(json.dumps(dict(pid=proc.pid,binary=str(exe),sha256=hashlib.sha256(exe.read_bytes()).hexdigest(),environment=env,started=time.time()),indent=2));print('launched',proc.pid)

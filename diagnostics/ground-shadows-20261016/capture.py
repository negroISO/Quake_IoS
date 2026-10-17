import os,sys,json,importlib.util
from pathlib import Path
R=Path('/Users/targus/Projects/Quake_IoS_Phase9_Fork');B=R/'build/ground-shadows-20261016'
os.environ['Q3_CATALYST_APP']=str(R/'build/local-catalyst/DerivedData/Build/Products/Release-maccatalyst/Q3_RT.app')
os.environ['Q3_TEST_SOURCE_ID']='ground-shadows-v1'
os.environ['Q3_WINDOW_HELPER']='/Users/targus/Movies/Quake3-Overnight-20261013/catalyst-motion-20261014/windows_all'
spec=importlib.util.spec_from_file_location('capture',R/'build/saved-map-materials-20261014/capture_catalyst.py');m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m)
m.B=B;m.STAMP='20261016-ground-shadows'
kind=sys.argv[1];enabled=int(sys.argv[2]);tag=sys.argv[3] if len(sys.argv)>3 else 'v1'
if tag=='baseline':
 m.APP=B/'baseline.app';m.EXE=m.APP/'Contents/MacOS/Q3_RT'
if kind=='ground':
 v={'name':'dm0_ground','map':'q3dm0','pos':[-676.311279,486.981934,24.125,-142.245483],'extra':'noclip;cl_pitchspeed 159.4555664;+lookdown;wait 10;-lookdown'}
elif kind=='pickup':
 v={'name':'dm0_pickup','map':'q3dm0','pos':[-810,600,24.125,15],'extra':'noclip;cl_pitchspeed 40;+lookdown;wait 10;-lookdown'}
else:
 source={'water':'dm2_water_rt_pbrdoor_control','mirror':'dm0_mirror_final_rt_20261015','door':'dm2_door_rt_pbr_final'}
 if kind=='dm1':v={'name':'dm1','map':'q3dm1','pos':[280,580,24,180],'extra':'cg_draw2D 1;cg_drawGun 1;+scores'}
 else:v=json.loads((R/'build/saved-map-materials-20261014/frames'/source[kind]/'manifest.json').read_text())['view']
v['prefix']='set r_rt_trace_scale 1;set r_rt_taa 0;set r_rt_denoise 1;set r_rt_denoise_metalfx4 1;set r_rt_entity_reflections 1;set r_rt_entities 0;set r_rt_entity_shadows '+str(enabled)+';set r_rt_reflections 1;set r_rt_gi 1;set r_pbr_displacement_factor 1;set r_pbr_parallax_scale .02;set r_rt_normal_scale 1;set r_rt_perf_hud 0;set r_rt_debug_view 0;set r_rt_debug_gbuffer 0;set cg_shadows 0'
v['environment']={'Q3_MATCH_PROFILE':'metal_1280_25','Q3_RT_REACTIVE_FX':'0','Q3_RT_WATER':'1','Q3_DIAG_GPU_ERRORS':'1','Q3_CAPTURE_START_FRAME':'140','Q3_CAPTURE_FRAMES':'3','Q3_CAPTURE_STRIDE':'15'}
if tag=='shadowonly':v['prefix']+=';set r_rt_entity_reflections 0'
if tag=='combat':v['extra']='cg_draw2D 1;cg_drawGun 1;give all;weapon 8;god;+attack'
m.run(v,'rt',suffix='_s'+str(enabled)+'_'+tag)

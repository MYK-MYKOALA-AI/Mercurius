"""Koa small-size motion suite. Original Mercurius and Koa artwork by MyKoala (CC BY 4.0).
Produces transparent PNGs only; this script is not imported by the native app.
blender -b -P Design/Koa/koa_motion_sets.py -- --theme Flux --out /tmp/flux
"""
import argparse, importlib.util, json, math, shutil, sys
from pathlib import Path
import bpy
from mathutils import Vector
from bpy_extras.object_utils import world_to_camera_view

STATES=(("walk",24),("think",48),("jump",36),("settle",36))
PERFORM={
    "Flux":   dict(stride=1.04, lift=.90, turn=30, tilt=-3.7, jump=.183, tuck=.038),
    "Alloy":  dict(stride=.78, lift=.65, turn=34, tilt=2.4, jump=.116, tuck=.021),
    "Matrix": dict(stride=.83, lift=1.19, turn=32, tilt=-1.8, jump=.213, tuck=.046),
}
def module(name,path):
    spec=importlib.util.spec_from_file_location(name,path)
    m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m);return m
def step(u):
    u=max(0.,min(1.,u));return u*u*(3-2*u)
def pulse(t,a,b,c):
    if t<=a or t>=c:return 0.
    return step((t-a)/(b-a)) if t<=b else 1-step((t-b)/(c-b))
def plateau(t,up,enter,exit,down):
    return step((t-up)/(enter-up))*(1-step((t-exit)/(down-exit)))
def freeze(sc):
    # Snapshot evaluated final hardware transforms/materials before removing the transition actions.
    # Omitting this step replays a neutral headset during the four independent clips.
    sc.frame_set(64);bpy.context.view_layer.update()
    for ob in bpy.data.objects:
        v=(ob.location.copy(),ob.rotation_euler.copy(),ob.scale.copy(),ob.hide_render)
        ob.animation_data_clear()
        ob.location,ob.rotation_euler,ob.scale,ob.hide_render=v
    for cv in bpy.data.curves:
        v=cv.bevel_factor_end;cv.animation_data_clear();cv.bevel_factor_end=v
    for mat in bpy.data.materials:
        nt=mat.node_tree
        if not nt or not nt.animation_data:continue
        shader=nt.nodes.get("Principled BSDF")
        if not shader:continue
        value={p:(tuple(shader.inputs[p].default_value) if p!="Emission Strength" else shader.inputs[p].default_value)
               for p in ("Base Color","Emission Color","Emission Strength")}
        nt.animation_data_clear()
        for p,v in value.items():shader.inputs[p].default_value=v
def author(g,R,theme,state,f,u):
    p=PERFORM[theme]; ang=2*math.pi*u
    pitch=roll=gazeX=gazeZ=ear=perk=dz=tuck=blink=hipLean=hipLift=0.
    fore=[0.,0.];footLift=[0.,0.]; left=[0.,8.,0.];right=[0.,-8.,0.]
    jaw=.12
    if state=="walk":
        amp=plateau(u,-.001,.14,.85,1.001)
        # Slightly more time on a planted foot for Alloy; Matrix has a gentle toe-led accent.
        phase=u + ({"Flux":0.0,"Alloy":-.019,"Matrix":.022}[theme])*math.sin(2*ang)
        for k in range(2):
            y,z=g.walk_foot(phase+.5*k)
            fore[k]=y*p["stride"]*amp;footLift[k]=(z-g.ANKLE_Z)*p["lift"]*amp
        swing=math.cos(2*math.pi*phase)*amp
        left=[(23 if theme=="Flux" else 14)*swing,8+3*amp,0.]
        right=[-(23 if theme=="Flux" else 14)*swing,-8-3*amp,0.]
        hipLean=(3.4 if theme=="Flux" else 2.0)*math.sin(ang)*amp
        hipLift=.015*math.sin(ang)**2*amp
        roll=-hipLean*.7;ear=(2.9 if theme=="Matrix" else 1.8)*math.sin(2*ang)*amp
        pitch=1.7*math.sin(2*ang)*amp
    elif state=="think":
        hold=plateau(u,.01,.28,.67,.99)
        glance=pulse(u,.06,.36,.69);blink=pulse(u,.55,.605,.67)
        if theme=="Flux":
            # One paw tucks in as the head tilts; the original short limbs never stretch.
            left=[-54*hold,8+44*hold,22*hold];roll=-6.2*hold;gazeX=-.024*glance;ear=3.5*hold
        elif theme=="Alloy":
            # Lift the opposite paw beneath the face and lean in to listen.
            right=[-46*hold,-8-56*hold,-18*hold];roll=5.8*hold;gazeX=.018*glance;perk=-4.7*hold
        else:
            # One quiet look to either side (no pulsing lights or digital strobe).
            roll=-3.8*hold;gazeX=.025*(pulse(u,.04,.25,.46)-pulse(u,.36,.56,.81))
            ear=4.2*hold;perk=-5.2*hold;left=[-12*hold,8+16*hold,4*hold]
        pitch=-2.2*hold;gazeZ=.012*hold;jaw=.12+.045*glance
    elif state=="jump":
        # Anticipation, one ballistic arc, then a compliant landing. Feet stay planted
        # during the crouch and overshoot. Only the airborne phase lifts both feet.
        pre=pulse(u,0.,.205,.32);hit=pulse(u,.72,.83,1.)
        t=min(1.,max(0.,(u-.32)/.40)); arc=4*t*(1-t)
        crouch=-.066*pre-.047*hit;dz=crouch+p["jump"]*arc
        for k in range(2):footLift[k]=-crouch+p["tuck"]*arc
        pitch=4.0*pre-4.9*arc+3.1*hit;ear=3*pre-5*arc+4.5*hit
        hipLean=1.5*arc;left=[-16*arc,8+29*arc,3*arc];right=[-16*arc,-8-29*arc,-3*arc]
        if theme=="Flux":left[1]+=10*arc;roll=-3.2*arc
        if theme=="Alloy":right[1]+=5*arc;roll=1.4*arc
        if theme=="Matrix":gazeZ=.025*arc;perk=-3.5*arc;roll=-2.3*arc
        blink=.35*hit;jaw=.12+.22*arc
    elif state=="settle":
        slow=pulse(u,.01,.32,.96)
        blink=pulse(u,.22,.29,.385)
        if theme=="Flux":
            roll=-2.4*slow;ear=2.6*pulse(u,.07,.30,.61);jaw=.12+.09*slow
        elif theme=="Alloy":
            pitch=4.1*slow;ear=-1.7*slow
        else:
            perk=-3.*pulse(u,.03,.20,.38)+1.7*pulse(u,.30,.50,.73);gazeZ=.011*slow
        hipLift=.007*slow
    g.key(R["root"],"location",f,(0.,0.,dz))
    g.key(R["root"],"rotation_euler",f,(0.,0.,math.radians(p["turn"])))
    for k,side in enumerate(("L","R")):g.place_foot(R,side,f,fore[k],g.ANKLE_Z+footLift[k])
    g.body_pose(R,f,lean=hipLean,lift=hipLift)
    g.key(R["head"],"rotation_euler",f,tuple(math.radians(v) for v in (pitch,p["tilt"]+roll,-5.)))
    g.arms(R,f,left,right);g.ears(R,f,ear,perk);g.look(R,f,gazeX,.008+gazeZ);g.lids(R,f,blink)
    g.mouth(R,f,jaw);g.mic(f,1.2) # constant, never a blinking indicator
def main():
    arg=argparse.ArgumentParser();arg.add_argument("--theme",required=True,choices=list(PERFORM))
    arg.add_argument("--out",type=Path,required=True);arg.add_argument("--size",type=int,default=192)
    arg.add_argument("--samples",type=int,default=18);arg.add_argument("--check-only",action="store_true")
    a=arg.parse_args(sys.argv[sys.argv.index("--")+1:])
    if not 144<=a.size<=512 or not 4<=a.samples<=128:arg.error("unsupported size/samples")
    here=Path(__file__).resolve().parent;g=module("koa_generator",here/"koa_build.py")
    prior=module("koa_transition_rig",here/"koa_transition_study.py");sc,R,_,_=prior.make(g,a.theme)
    freeze(sc);sc.render.film_transparent=True;bpy.data.objects["StudyGround"].hide_render=True
    sc.camera.data.ortho_scale=3.54;sc.camera.location=(1.2,-9,2.89)
    sc.camera.rotation_euler=(Vector((0,0,1.45))-sc.camera.location).to_track_quat("-Z","Y").to_euler()
    sc.render.engine="CYCLES";sc.cycles.samples=a.samples;sc.cycles.use_denoising=False
    sc.cycles.use_adaptive_sampling=True;sc.cycles.adaptive_threshold=.050
    sc.cycles.max_bounces=4;sc.cycles.diffuse_bounces=2;sc.cycles.glossy_bounces=2;sc.cycles.transparent_max_bounces=4
    sc.cycles.seed=7;sc.cycles.use_animated_seed=False
    sc.render.resolution_x=sc.render.resolution_y=a.size;sc.render.resolution_percentage=100
    cursor=1;intervals=[]
    for state,n in STATES:
        for i in range(n):author(g,R,a.theme,state,cursor+i,i/(n-1))
        intervals.append((state,cursor,n));cursor+=n
    all_clip_receipts=[]
    for state,start,n in intervals:
        z=[]; planted=[];visible=[]; transformEnds=[]; minimum=1.
        for i in range(n):
            sc.frame_set(start+i);view=bpy.context.evaluated_depsgraph_get()
            heights=[R["ankle"+side].matrix_world.translation.z-g.ANKLE_Z for side in ("L","R")]
            assert min(heights)>-.0002,(a.theme,state,i,heights)
            planted.append(min(heights));z.append(max(heights))
            for role in ("earL","earR","ankleL","ankleR","head"):
                point=world_to_camera_view(sc,sc.camera,R[role].matrix_world.translation)
                minimum=min(minimum,point.x,1-point.x,point.y,1-point.y)
            if i in (0,n-1):
                roles=("root","head","body","ankleL","ankleR","armL","armR","lidL","lidR")
                transformEnds.append([v for role in roles for row in R[role].matrix_world for v in row])
        assert minimum>.04,(a.theme,state,"off-frame",minimum)
        assert max(abs(x-y) for x,y in zip(*transformEnds))<.001,(a.theme,state,"end pose seam")
        if state=="walk":assert max(planted)<.0002 and max(z)>.06
        elif state=="jump":assert max(planted)>.13 and abs(z[0])<.0002 and abs(z[-1])<.0002
        else:assert max(z)<.0002
        all_clip_receipts.append(dict(state=state,frames=n,peak_foot=round(max(z),4),min_projection_margin=round(minimum,3)))
    print("PASS_4_STATES",a.theme,json.dumps(all_clip_receipts),flush=True)
    if a.check_only:return
    a.out.mkdir(parents=True,exist_ok=True)
    for state,start,n in intervals:
        dest=a.out/state;dest.mkdir(exist_ok=True)
        for i in range(n):
            sc.frame_set(start+i);sc.render.filepath=str(dest/f"{i+1:02d}.png");bpy.ops.render.render(write_still=True)
        print("PASS_RENDER",a.theme,state,n,flush=True)
    shutil.copyfile(a.out/"settle"/"36.png",a.out/"still.png")
    (a.out/"manifest.json").write_text(json.dumps(dict(theme=a.theme,source_size=a.size,rate=24,
        clips=all_clip_receipts,reduced_motion="still.png"),indent=2))
if __name__=="__main__":main()

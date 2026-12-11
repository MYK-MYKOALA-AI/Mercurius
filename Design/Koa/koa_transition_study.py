"""Mercurius Koa: neutral-to-theme hardware motion. Additive off-app Blender study.
blender -b -P Design/Koa/koa_transition_study.py -- --theme Flux --out /tmp/flux
Original artwork by MyKoala, modified rig/motion/staging, CC BY 4.0.
"""
import argparse, importlib.util, json, math, sys
from pathlib import Path
import bpy
from mathutils import Vector
from bpy_extras.object_utils import world_to_camera_view

N=64
def loadmod(name,path):
    spec=importlib.util.spec_from_file_location(name,path)
    m=importlib.util.module_from_spec(spec); spec.loader.exec_module(m);return m
def smooth(x):
    t=min(1.,max(0.,x));return t*t*(3-2*t)
def reach(f,a,b):return smooth((f-a)/(b-a))
def bump(f,a,b,c):return reach(f,a,b)*(1-reach(f,b,c))
def key(o,prop,f,value):
    setattr(o,prop,value);o.keyframe_insert(prop,frame=f)
def stem(name,parent,xyz):
    o=bpy.data.objects.new(name,None);bpy.context.collection.objects.link(o);o.parent=parent;o.location=xyz;return o
def solid(name,parent,xyz,dim,mat):
    bpy.ops.mesh.primitive_cube_add(size=1)
    o=bpy.context.object;o.name=name
    for v in o.data.vertices:
        v.co.x*=dim[0];v.co.y*=dim[1];v.co.z*=dim[2]
    o.parent=parent;o.location=xyz;o.data.materials.append(mat)
    bevel=o.modifiers.new("machined roundover","BEVEL");bevel.width=.006;bevel.segments=3
    return o
def filament(name,parent,r,zoff,start,end,mat):
    data=bpy.data.curves.new(name,"CURVE");data.dimensions="3D";data.resolution_u=2
    data.bevel_depth=.0125;data.bevel_resolution=3;data.use_fill_caps=True
    sp=data.splines.new("POLY");sp.points.add(47)
    for i,p in enumerate(sp.points):
        t=i/47; ang=math.radians(start+(end-start)*t)
        p.co=(.020,r*math.cos(ang),zoff+r*math.sin(ang),1.)
    o=bpy.data.objects.new(name,data);bpy.context.collection.objects.link(o);o.parent=parent
    o.data.materials.append(mat);return o
def color_mix(a,b,t):return tuple(x+(y-x)*t for x,y in zip(a,b))
def make(g,theme):
    P=Path(__file__).resolve().parent
    studio=loadmod("theme_base",P/"koa_theme_study.py")
    scene=g.reset();R=g.build(articulate=True);g.lights_camera()
    studio.studio(g,R,"Flux") # one and the same neutral start for ALL themes
    for ob in list(bpy.data.objects):
        if ob.name.startswith("CopperStitch"):bpy.data.objects.remove(ob,do_unlink=True)
    g.clear_anim(R)
    inputs=lambda n:g.MATS[n].node_tree.nodes["Principled BSDF"].inputs
    inputs("Ground")["Base Color"].default_value=(*g.srgb("#B9C1BC"),1.)
    cam=scene.camera;cam.data.ortho_scale=3.12
    cam.location=(1.3,-9,3.0)
    cam.rotation_euler=(Vector((0,0,1.48))-cam.location).to_track_quat("-Z","Y").to_euler()
    tone={"Flux":("#B96B42","#FFD195"),"Alloy":("#6A8199","#D3EAFF"),"Matrix":("#2D7965","#A4FFD2")}[theme]
    a=g.principled("HardwareAccent",g.srgb(tone[1]),rough=.29,coat=.28,emission=(g.srgb(tone[1]),.25))
    b=g.principled("HardwareDeep",g.srgb(tone[0]),rough=.34,coat=.30)
    b.node_tree.nodes["Principled BSDF"].inputs["Metallic"].default_value=.67 if theme=="Alloy" else .28
    mats=[];motions=[];mounts=[]
    for sign in (-1,1):
        mount=g.empty("TransitionMount"+str(sign),(sign*1.071,-.075,1.64),R["head"])
        mount.rotation_euler.z=math.radians(-18 if sign==1 else -162);mounts.append(mount)
        if theme=="Flux":
            for i,(r,z,st,en,mat) in enumerate(((.170,0,-110,168,a),(.111,.006,105,380,b))):
                ob=filament("FluxFilament",mount,r,z,st,en,mat)
                mats.append(ob);motions.append(("strand",ob,i))
        elif theme=="Alloy":
            for i,(u,v) in enumerate(((-.133,.018),(-.038,.037),(.054,.015))):
                hinge=stem("AlloyHinge",mount,(.018,u,v))
                leaf=solid("AlloyFlap",hinge,(0,.035,0),(.018,.071,.19 if i==1 else .16),a if i==1 else b)
                # A bright leading edge is physically attached to each articulating plate.
                edge=solid("MachinedEdge",hinge,(.013,.064,0),(.008,.011,.13),a)
                mats.extend((leaf,edge));motions.append(("hinge",hinge,i))
        else:
            for row in range(3):
                for col in range(3):
                    i=row*3+col
                    cell=solid("MatrixCell",mount,(.012,(col-1)*.095,(1-row)*.088),
                               (.019,.072,.068),a if i in (0,2,4,6,8) else b)
                    mats.append(cell);motions.append(("cell",cell,i))
    neutral=g.srgb("#5B6369")
    for f in range(1,N+1):
        progress=reach(f,12,42)
        for mat,channel,c in (("Orange","Base Color",tone[0]),("MicLight","Base Color",tone[1]),
                              ("MicLight","Emission Color",tone[1])):
            pin=inputs(mat)[channel];pin.default_value=(*color_mix(neutral,g.srgb(c),progress),1.)
            pin.keyframe_insert("default_value",frame=f)
        # The authored hardware is completely absent from Cycles before its reveal.
        for ob in mats:key(ob,"hide_render",f,f<13)
        for kind,ob,i in motions:
            if kind=="strand":
                t=reach(f,13+7*i,37+9*i);key(ob.data,"bevel_factor_end",f,max(.00001,t))
                key(ob,"scale",f,(1.,1.,max(.00001,min(1.,t*12))))
            elif kind=="hinge":
                t=reach(f,14+4*i,39+4*i);settle=bump(f,32+4*i,40+4*i,48+4*i)
                zrot=math.radians(88*(1-t)-8*settle)
                key(ob,"rotation_euler",f,(0.,0.,zrot))
                # Stow the leaves beneath the cup face before the hinges start.
                pos=ob.location.copy();pos.x=-.075+.101*t;key(ob,"location",f,pos)
            else:
                row,col=divmod(i,3);start=13+3*(row+col);t=reach(f,start,start+18)
                key(ob,"rotation_euler",f,(0.,math.radians(89*(1-t)),0.))
                key(ob,"scale",f,(1.,.05+.95*t,.05+.95*t))
                p=ob.location.copy();p.x=-.037+.059*t;key(ob,"location",f,p)
        # Same calm opening pose; gaze leads the hardware, followed by hand/ear response.
        curious=bump(f,6,24,60);spring=bump(f,32,41,55)
        degree=math.radians
        key(R["root"],"rotation_euler",f,(0.,0.,degree(49+5*curious)))
        crouch=-.026*bump(f,24,32,40)
        hop=.11*spring if theme=="Matrix" else 0.
        key(R["root"],"location",f,(0.,0.,crouch+hop))
        for side in ("L","R"):g.place_foot(R,side,f,0.,g.ANKLE_Z-crouch+.025*spring*(theme=="Matrix"))
        g.body_pose(R,f,pitch=-2*spring,lean=1.5*curious)
        key(R["head"],"rotation_euler",f,(degree(-3*spring),degree(-2-4*curious),degree(-6+5*curious)))
        g.look(R,f,-.023*curious,.008+.011*spring)
        g.ears(R,f,1.5*curious+4*spring,perk=-3*curious)
        blink=bump(f,6,8,12)
        g.lids(R,f,blink);g.mouth(R,f,.1+.20*spring);g.mic(f,.9+.8*progress)
        raise_paw=bump(f,15,29,53)*(47 if theme=="Alloy" else 18)
        g.arms(R,f,(-.6*raise_paw,8+raise_paw,0),(0,-8-4*spring,0))
    scene.frame_start=1;scene.frame_end=N;scene.frame_set(1)
    return scene,R,motions,mounts
def check(scene,theme,motions,mounts):
    # Verify actual animated datablocks, not a color-only transition.
    def evidence(f):
        scene.frame_set(f)
        return [ob.data.bevel_factor_end if k=="strand" else ob.rotation_euler.z if k=="hinge" else ob.rotation_euler.y for k,ob,i in motions]
    at1=evidence(1);mid=evidence(29);end=evidence(N)
    assert all(abs(i-j)>.9 for i,j in zip(at1,end)),(theme,at1,end)
    assert any(abs(i-j)>.01 and abs(k-j)>.01 for i,j,k in zip(at1,mid,end)),theme
    assert max(mid)-min(mid)>.01, (theme,"all parts move identically")
    print("PASS_GEOMETRY", theme, len(motions), "parts; neutral != moving != settled",flush=True)
def main():
    P=argparse.ArgumentParser()
    P.add_argument("--theme",choices=["Flux","Alloy","Matrix"],required=True);P.add_argument("--out",type=Path,required=True)
    P.add_argument("--size",type=int,default=320);P.add_argument("--samples",type=int,default=20)
    P.add_argument("--check-only",action="store_true")
    a=P.parse_args(sys.argv[sys.argv.index("--")+1:])
    if not 128<=a.size<=1024 or not 4<=a.samples<=256:P.error("size/samples out of bounds")
    g=loadmod("koa_generator",Path(__file__).with_name("koa_build.py"))
    sc,R,motions,mounts=make(g,a.theme);check(sc,a.theme,motions,mounts)
    if a.check_only:return
    sc.render.engine="CYCLES";sc.cycles.samples=a.samples;sc.cycles.use_denoising=False
    sc.cycles.use_adaptive_sampling=True;sc.cycles.adaptive_threshold=.045
    sc.cycles.max_bounces=4;sc.cycles.diffuse_bounces=2;sc.cycles.glossy_bounces=2;sc.cycles.transparent_max_bounces=4
    sc.cycles.seed=7;sc.cycles.use_animated_seed=False
    sc.render.resolution_x=sc.render.resolution_y=a.size;sc.render.resolution_percentage=100
    a.out.mkdir(parents=True,exist_ok=True); centers=[]
    for f in range(1,N+1):
        sc.frame_set(f)
        mount=min(mounts,key=lambda ob:(ob.matrix_world.translation-sc.camera.location).length)
        p=world_to_camera_view(sc,sc.camera,mount.matrix_world.translation)
        centers.append([round(p.x*a.size,3),round((1-p.y)*a.size,3)])
        sc.render.filepath=str(a.out/f"{f:02d}.png");bpy.ops.render.render(write_still=True)
    (a.out/"centers.json").write_text(json.dumps(centers))
    print(f"PASS_RENDER {a.theme} {N} true frames {a.size}px {a.samples} samples",flush=True)
if __name__=="__main__":main()

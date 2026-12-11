"""Opt-in Blender portrait/motion study. Requires the articulated generator next to this file.
blender -b -P Design/Koa/koa_theme_study.py -- --theme Flux --motion walk --out /tmp/flux
No native resources, installation, display capture, or network. Original seven clips not touched.
"""
import argparse
import importlib.util
import math
import sys
from pathlib import Path
import bpy
from mathutils import Vector

COLORS = {
    "Flux": ("#CB7146", "#FFF3D9", "#CDA58F", "#FFCD8B"),
    "Alloy": ("#718DA3", "#DCECF6", "#A5BCCD", "#93D8FF"),
    "Matrix": ("#2E7964", "#DCEDDF", "#A0BAA6", "#9BFFD1"),
}

def studio(g, R, theme):
    accent, cream, ground, light = COLORS[theme]
    def shader(material):
        return g.MATS[material].node_tree.nodes["Principled BSDF"].inputs
    def tint(material, value):
        shader(material)["Base Color"].default_value = (*g.srgb(value), 1)
    tint("Fur", "#909BA0"); tint("Cream", cream); tint("Iris", "#735037")
    tint("Orange", accent); tint("MicLight", light)
    shader("MicLight")["Emission Color"].default_value = (*g.srgb(light), 1)
    shader("Orange")["Metallic"].default_value = 0.52 if theme == "Alloy" else 0.27
    shader("Orange")["Roughness"].default_value = 0.24 if theme == "Alloy" else 0.37
    shader("Nose")["Coat Weight"].default_value = 0.31
    shader("Catch")["Emission Strength"].default_value = 2.25
    # Larger pupils with two asymmetric highlights; keep original two eyes, nose, ears and headset.
    for sign,side in ((-1,"L"),(1,"R")):
        eye = R["eye"+side]
        eye.scale = (1.12,1.08,1.13)
        R["lid"+side].scale = eye.scale.copy()
        brow = bpy.data.objects["Brow"+side]
        brow.location.z += 0.022; brow.rotation_euler.y = math.radians(7*sign)
        glint = bpy.data.objects["Catch1"+side]
        glint.scale.x *= 1.16; glint.scale.z *= 1.08
    g.principled("StudioDetail", g.srgb(light), rough=0.36, emission=(g.srgb(light),0.4))
    def badge(name, pos, scale):
        bpy.ops.mesh.primitive_cube_add(size=2, location=(0,0,0))
        ob = bpy.context.object; ob.name=name; ob.scale=scale
        ob.data.materials.append(g.MATS["StudioDetail"]); g.place(ob,pos,R["head"])
        return ob
    for sign in (-1,1):
        # Motifs are real modelling on each outer ear cup, not image recolouring.
        if theme=="Matrix":
            for row,col in ((0,0),(0,2),(1,1),(2,0),(2,2)):
                badge("Pixel", (sign*1.087,-0.059+(col-1)*0.060,1.64+(row-1)*0.060), (.009,.019,.019))
        elif theme=="Alloy":
            for dz in (-.037,.037):
                badge("MachinedSlot", (sign*1.087,-0.062,1.64+dz), (.009,.085,.011))
        else:
            for row,(y,z) in enumerate(((-.10,1.60),(-.058,1.64),(-.016,1.68))):
                badge("CopperStitch", (sign*1.087,y,z), (.009,.020,.014))
    # An actual matte ground catches both feet's shadows. The gap increases during flight.
    bpy.ops.mesh.primitive_plane_add(size=200,location=(0,0,g.FLOOR_Z-0.001))
    floor = bpy.context.object; floor.name="StudyGround"
    floor.data.materials.append(g.principled("Ground",g.srgb(ground),rough=0.94))
    sc=bpy.context.scene; sc.render.film_transparent=False
    sc.world.node_tree.nodes["Background"].inputs[1].default_value=0.46
    # Turn the camera toward the face, not a side view; preserve a small turn to show the gait.
    cam=sc.camera; cam.data.type="ORTHO"; cam.data.ortho_scale=3.47
    cam.location=(1.35,-9,3.1)
    cam.rotation_euler=(Vector((0,0,1.46))-cam.location).to_track_quat("-Z","Y").to_euler()
    for name,energy,size,pos in (("Key",390,4.0,(-3,-3.2,5.7)),("Fill",245,4.4,(2,-3.0,3.2)),
                                 ("Rim",290,3.1,(1.8,2.1,4.6)),("Kicker",115,2.4,(-3.0,1.7,3.7))):
        ob=bpy.data.objects[name]; ob.data.energy=energy; ob.data.size=size; ob.location=pos
        ob.rotation_euler=(Vector((0,0,1.28))-ob.location).to_track_quat("-Z","Y").to_euler()
    return sc

def expression(g,R,motion,theme):
    # The old locomotion study never explicitly opened the eyelid dome. Give Koa an alert, gentle
    # gaze and a real blink rather than leaving a half-lowered resting dome over each pupil.
    last=25 if motion=="walk" else 24
    for f in range(1,last+1):
        t=(f-1)/24; angle=2*math.pi*t; arc=max(0,1-((f-14)/4)**2) if motion=="jump" else 0
        g.key(R["root"],"rotation_euler",f,(0,0,math.radians(25)))
        g.key(R["head"],"rotation_euler",f,
              (math.radians(1.5*math.sin(angle)-4*arc), math.radians(-4+3*math.sin(angle)),
               math.radians(-7+2*math.sin(angle))))
        if theme=="Alloy" and motion=="walk":
            # A single smooth little hello on the outer paw over one complete walk loop.
            wave=(1-math.cos(angle))/2
            g.arms(R,f,(-8*wave+10*math.cos(angle),10+58*wave,14*wave*math.sin(2*angle)),
                   (-16*math.cos(angle),-9,0))
            g.key(R["head"],"rotation_euler",f,(math.radians(-2*wave),math.radians(-3-4*wave),math.radians(-7)))
        g.look(R,f,-.008+.010*math.sin(angle),.009+.014*arc)
        # A slight smile opens at the apex; never replace the existing muzzle or mouth.
        g.mouth(R,f,.13+.16*arc+.025*math.sin(angle))
        g.ears(R,f,2.2*math.sin(angle)+(4.3*arc),perk=-1.8)
        g.mic(f,1.3+.5*arc+.25*(1+math.sin(angle))/2)
    # Close the lid once during landing (no flashing). Walking stays wide-eyed across its seam.
    g.lids(R,1,0);g.lids(R,last,0)
    if motion=="jump":g.blink(R,18,4)
    g.finish_curves(motion,last-1 if motion=="walk" else last)

def main():
    p=argparse.ArgumentParser()
    p.add_argument("--theme",choices=list(COLORS),required=True);p.add_argument("--motion",choices=("walk","jump"),required=True)
    p.add_argument("--out",type=Path,required=True);p.add_argument("--size",type=int,default=256)
    p.add_argument("--samples",type=int,default=32)
    args=p.parse_args(sys.argv[sys.argv.index("--")+1:] if "--" in sys.argv else [])
    if not 128 <= args.size <= 1024 or not 4 <= args.samples <= 256: p.error("study size or samples out of bounds")
    spec=importlib.util.spec_from_file_location("koa_asset_generator",Path(__file__).with_name("koa_build.py"))
    g=importlib.util.module_from_spec(spec);spec.loader.exec_module(g)
    # g.reset targets the generator's production SDK; 4.x calls the same Eevee engine EEVEE_NEXT.
    sc=g.reset(); R=g.build(articulate=True); g.lights_camera()
    sc=studio(g,R,args.theme);g.clear_anim(R);g.LOCOMOTION[args.motion](R)
    expression(g,R,args.motion,args.theme)  # finish each F-curve only once
    sc.render.engine="CYCLES";sc.cycles.samples=args.samples;sc.cycles.use_denoising=False
    sc.cycles.use_adaptive_sampling=True;sc.cycles.adaptive_threshold=.045
    sc.cycles.max_bounces=4;sc.cycles.diffuse_bounces=2;sc.cycles.glossy_bounces=2;sc.cycles.transparent_max_bounces=4
    sc.cycles.seed=7; sc.cycles.use_animated_seed=False
    sc.render.resolution_x=sc.render.resolution_y=args.size;sc.render.resolution_percentage=100
    args.out.mkdir(parents=True,exist_ok=True)
    for f in range(1,25):
        sc.frame_set(f);sc.render.filepath=str(args.out/f"{f:02d}.png");bpy.ops.render.render(write_still=True)
    print(f"PASS_RENDER {args.theme} {args.motion} 24 frames {args.size}px {args.samples} samples",flush=True)

if __name__=="__main__":
    main()

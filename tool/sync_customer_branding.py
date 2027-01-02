"""Resolve published Cliente resources before an authorized main build.
Never use Conductor, mascot or logo to generate launcher or startup images.
An unconfigured optional catalog preserves every bundled resource.
"""
import argparse, io, json, os, pathlib, re, urllib.request, urllib.error
from PIL import Image, ImageOps

PROJECT = "dfb41cea-a812-46f2-b511-7a60bd3d78af"
ROOT = pathlib.Path(__file__).resolve().parent.parent

def fetch(req, limit=2_100_000):
    with urllib.request.urlopen(req, timeout=12) as res:
        body = res.read(limit + 1)
        if len(body) > limit:
            raise ValueError("Brand asset exceeds size limit")
        return body

def load_catalog(base, key):
    request = urllib.request.Request(base + "/rest/v1/rpc/get_public_app_brand_assets_v1",
        data=json.dumps({"target_project_id":PROJECT,"target_app_key":"cliente"}).encode(),
        headers={"Content-Type":"application/json","apikey":key,"Authorization":"Bearer "+key})
    try:
        rows=json.loads(fetch(request, 65536))
    except urllib.error.HTTPError as exc:
        if exc.code == 404: # compatibility while new catalog is not installed
            return {}
        raise
    if not isinstance(rows,list):
        raise ValueError("Unexpected branding response")
    result={}
    for row in rows:
        if row.get("asset_key") not in ("exterior","startup"):
            continue
        k=row["asset_key"]; path=row["object_path"]
        pattern=rf"{PROJECT}/" + (r"favicon-[0-9a-fA-F-]{36}\.png" if k=="exterior" else r"logo-[0-9a-fA-F-]{36}\.(png|webp)")
        if not re.fullmatch(pattern,path):
            raise ValueError("Invalid asset path")
        result[k]=path
    return result

def image_at(base, path):
    src=Image.open(io.BytesIO(fetch(base+"/storage/v1/object/public/project-branding/"+path)))
    if max(src.size)>2048 or min(src.size)<16 or src.format not in ("PNG","WEBP"):
        raise ValueError("Invalid public brand image")
    return src.convert("RGBA")

def png(im):
    out=io.BytesIO(); im.save(out,format="PNG"); return out.getvalue()

def resize(im,n): return im.resize((n,n),Image.Resampling.LANCZOS)
def fit(im,n):
    out=Image.new("RGBA",(n,n))
    content=ImageOps.contain(im,(n,n),Image.Resampling.LANCZOS)
    out.alpha_composite(content,((n-content.width)//2,(n-content.height)//2))
    return out

def main():
    p=argparse.ArgumentParser(); p.add_argument("--target",choices=("web","android"),required=True)
    args=p.parse_args()
    base=os.environ["SUPABASE_URL"].rstrip("/")
    if not re.fullmatch(r"https://[a-z0-9]+\.supabase\.co",base):
        raise ValueError("Expected HTTPS Supabase origin")
    rows=load_catalog(base,os.environ["SUPABASE_PUBLISHABLE_KEY"])
    outputs={}
    if "exterior" in rows:
        folder=rows["exterior"].removesuffix(".png")
        def variant(name,n):
            im=image_at(base,folder+"/"+name+".png")
            if im.size!=(n,n): raise ValueError("Unexpected icon variant size")
            return im
        if args.target=="web":
            outputs["web/favicon.png"]=png(resize(variant("favicon-48",48),64))
            for n in (192,512):
                outputs[f"web/icons/Icon-{n}.png"]=png(variant(f"pwa-{n}",n))
                outputs[f"web/icons/Icon-maskable-{n}.png"]=png(variant(f"maskable-{n}",n))
        else:
            launcher=variant("android-launcher-192",192); fg=variant("adaptive-foreground-432",432)
            bg=variant("adaptive-background-432",432); color=bg.getpixel((0,0))
            if color[3]!=255 or bg.getextrema()[:3]!=tuple((v,v) for v in color[:3]):
                raise ValueError("Expected uniform opaque adaptive background")
            for den,n,fg_n in zip(("mdpi","hdpi","xhdpi","xxhdpi","xxxhdpi"),(48,72,96,144,192),(108,162,216,324,432)):
                outputs[f"android/app/src/main/res/mipmap-{den}/ic_launcher.png"]=png(resize(launcher,n))
                outputs[f"android/app/src/main/res/mipmap-{den}/ic_launcher_foreground.png"]=png(resize(fg,fg_n))
            hex_color="#%02X%02X%02X"%color[:3]
            outputs["android/app/src/main/res/values/tuktuk_launcher_colors.xml"]=(
                '<?xml version="1.0" encoding="utf-8"?>\n<resources>\n'
                f'    <color name="tuktuk_launcher_background">{hex_color}</color>\n</resources>\n').encode()
    if "startup" in rows:
        im=image_at(base,rows["startup"])
        if args.target=="web": outputs["web/startup-brand.png"]=png(fit(im,512))
        else: outputs["android/app/src/main/res/drawable-nodpi/tuktuk_splash.png"]=png(fit(im,360))
    # Resolve and validate all resources before writing any; CI operates on disposable checkout.
    for path,body in outputs.items(): (ROOT/path).write_bytes(body)
    print(f"Cliente branding: {len(outputs)} independent resources, target={args.target}")
if __name__ == "__main__": main()

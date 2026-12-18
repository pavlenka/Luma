from PIL import Image,ImageDraw,ImageFilter,ImageChops
import sys,pathlib
def grad(w,h,colors):
 a=Image.new('RGB',(1,len(colors)));a.putdata(colors);return a.resize((w,h),Image.Resampling.BILINEAR)
for i in range(3):
 im=grad(1024,1024,[(39,46,99),(9,14,42),(35,15,73)]).convert('RGBA')
 d=ImageDraw.Draw(im)
 for j,(c,b) in enumerate([((99,247,254),(4,95,198)),((252,117,214),(94,34,217)),((255,153,95),(101,34,169))]):
  a=Image.new('RGBA',im.size);p=grad(542,572,[b,c,(255,229,170)]).convert('RGBA')
  t=ImageDraw.Draw(p);t.ellipse((287,119,427,259),fill='#fff9d9')
  t.polygon([(0,385),(147,207),(319,379),(446,268),(542,370),(542,572),(0,572)],fill='#7844bd')
  t.polygon([(0,343),(222,448),(542,304),(542,572),(0,572)],fill='#342181')
  t.polygon([(0,430),(245,511),(542,420),(542,572),(0,572)],fill='#141451')
  mask=Image.new('L',p.size);ImageDraw.Draw(mask).rounded_rectangle((0,0,541,571),58,255);p.putalpha(mask);t.rounded_rectangle((0,0,541,571),58,outline='white',width=12)
  a.alpha_composite(p,(142+j*92,178+j*54));a=a.rotate([18,0,-12][j]+i*5,Image.Resampling.BICUBIC)
  sh=Image.new('RGBA',im.size);sh.putalpha(a.getchannel('A').filter(ImageFilter.GaussianBlur(26)));im=Image.alpha_composite(Image.alpha_composite(im,sh),a)
 light=Image.new('RGB',im.size);d=ImageDraw.Draw(light)
 for j,col in enumerate(['#ff6530','#ffcb4e','#96ffe3','#549fff','#9b6aff']):
  y=110+90*j+i*62;d.polygon([(511,514),(980,y),(980,y+85)],fill=col)
 d.line((0,743,520,510),'white',16);d.ellipse((481,481,545,545),'white')
 im=ImageChops.screen(im.convert('RGB'),light.filter(ImageFilter.GaussianBlur(16)));im=ImageChops.screen(im,light.filter(ImageFilter.GaussianBlur(4)))
 mask=Image.new('L',im.size);ImageDraw.Draw(mask).rounded_rectangle((68,68,956,956),202,255);im.putalpha(mask)
 im.resize((256,256)).save(sys.argv[1]+'/option%d.png'%i)
 if i==1:
  im.save('docs/icon.png')
  path=pathlib.Path(sys.argv[1])/'Luma.iconset';path.mkdir(exist_ok=True)
  for n in [16,32,128,256,512]:
   for k in [1,2]: im.resize((n*k,n*k),Image.Resampling.LANCZOS).save(path/('icon_%dx%d%s.png'%(n,n,'@2x' if k==2 else '')))

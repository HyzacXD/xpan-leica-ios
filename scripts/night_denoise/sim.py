import os, torch, torch.nn as nn, torch.nn.functional as F, numpy as np, glob, sys, math
from PIL import Image
torch.set_num_threads(12)
WORK=os.environ.get('WORK','work').rstrip('/')+'/'; D=WORK
class FFD(nn.Module):
    def __init__(s):
        super().__init__()
        L=[nn.Conv2d(13,96,3,1,1),nn.ReLU()]
        for _ in range(10): L+=[nn.Conv2d(96,96,3,1,1),nn.ReLU()]
        L+=[nn.Conv2d(96,12,3,1,1)]
        s.model=nn.Sequential(*L)
    def forward(s,x,m): # m: [B,1,H,W] full-res sigma
        return F.pixel_shuffle(s.model(torch.cat([F.pixel_unshuffle(x,2),F.avg_pool2d(m,2)],1)),2)
def load(p=None):
    n=FFD(); n.load_state_dict(torch.load(p or WORK+'ffdnet_safe.pt',weights_only=True)); return n.eval()
def eotf(x): return torch.where(x<=0.04045,x/12.92,((x+0.055)/1.055).clamp(min=0)**2.4)
def oetf(x):
    x=x.clamp(0,1); return torch.where(x<=0.0031308,12.92*x,1.055*x.clamp(min=1e-9)**(1/2.4)-0.055)
def img(p):
    a=torch.from_numpy(np.asarray(Image.open(p).convert('RGB')).copy()).float()/255
    return a.permute(2,0,1)[None]
def bayer_dm(m):
    """m [1,3,H,W] noisy full rgb -> sample RGGB -> bilinear demosaic"""
    H,W=m.shape[-2:]; R=torch.zeros(1,1,H,W);B=R.clone();G=R.clone()
    R[...,0::2,0::2]=1;B[...,1::2,1::2]=1;G[...,0::2,1::2]=1;G[...,1::2,0::2]=1
    k=torch.tensor([[.25,.5,.25],[.5,1,.5],[.25,.5,.25]])[None,None]
    kg=torch.tensor([[0,.25,0],[.25,1,.25],[0,.25,0]])[None,None]
    f=lambda c,M,k:F.conv2d(F.pad(c*M,(1,1,1,1),mode='reflect'),k)
    return torch.cat([f(m[:,0:1],R,k),f(m[:,1:2],G,kg),f(m[:,2:3],B,k)],1)
def shift(x,dx,dy):
    H,W=x.shape[-2:]
    th=torch.tensor([[[1,0,2*dx/W],[0,1,2*dy/H]]],dtype=torch.float32)
    return F.grid_sample(x,F.affine_grid(th,x.shape,align_corners=False),mode='bilinear',padding_mode='reflection',align_corners=False)
WB=torch.tensor([1.9,1.0,1.7]).view(1,3,1,1)
def burst(clean,N=6,a=0.004,b=2e-6,ev=0.12,motion=True,seed=0):
    """returns merged linear (scaled so scene is `ev` dark), weight map"""
    g=torch.Generator().manual_seed(seed); y=clean*ev
    H,W=y.shape[-2:]; acc=torch.zeros_like(y); w=torch.zeros(1,1,H,W)
    # motion zone: only 1 frame contributes
    M=torch.ones(1,1,H,W)
    if motion: M[...,H//4:H//2,W//4:W//2]=0
    for i in range(N):
        raw=y/WB
        raw=raw+torch.randn(raw.shape,generator=g)*(a*raw+b).sqrt()
        f=bayer_dm(raw)*WB
        if i: 
            d=(torch.rand(2,generator=g)*2-1); f=shift(f,float(d[0]),float(d[1]))
        f=f.clamp(min=0)
        wt=torch.ones_like(w) if i==0 else M*0.92+1e-3
        acc+=f*wt; w+=wt
    return acc/w,w
def tone_gain(y):
    """approx of LunaNightAccumulator.finalize local lift (from clean: same gain for all candidates)"""
    L=(y*torch.tensor([.2126,.7152,.0722]).view(1,3,1,1)).sum(1,True)
    med=L.median().clamp(min=1e-4); aE=1-(1-torch.log(torch.tensor(.175))/torch.log(med)).clamp(.08,.62) if med<.175 else torch.tensor(.92)
    aE=aE.clamp(min=.38)
    base=F.avg_pool2d(F.pad(L,(16,16,16,16),mode='reflect'),33,1).clamp(min=2e-4)
    return (base**(aE-1)).clamp(1,8)
def psnr(a,b): return float(-10*torch.log10(((a-b)**2).mean()))
def ssim(a,b):
    k=torch.ones(1,1,8,8)/64; a=a.mean(1,True);b=b.mean(1,True);m=lambda x:F.conv2d(x,k)
    ma,mb=m(a),m(b);va,vb,c=m(a*a)-ma**2,m(b*b)-mb**2,m(a*b)-ma*mb
    return float((((2*ma*mb+1e-4)*(2*c+9e-4))/((ma**2+mb**2+1e-4)*(va+vb+9e-4))).mean())
# ---- classic Iro denoiser port (corner-cast passes omitted) ----
def ss(a,b,x): t=((x-a)/(b-a)).clamp(0,1); return t*t*(3-2*t)
def classic(rgb,iso,N,strength=1.05):
    n=min(1,max(0,(iso-100)/2400)); prior=(.012+.036*n)*max(.38,min(1,1.9/math.sqrt(N)))
    small=F.interpolate(rgb,(256,256),mode='bilinear'); Yc=(.25*small[:,0]+.5*small[:,1]+.25*small[:,2])[:,None]
    v=F.conv2d(Yc,torch.tensor([[1.,-2,1],[-2,4,-2],[1,-2,1]])[None,None]).abs(); meas=float(math.sqrt(math.pi/2)*v[v<.35].mean()/6)
    meas=max(.004,min(.085,meas)); eff=max(meas*.85,meas*.6+prior*.4)*strength
    r,g,b=rgb[:,0:1],rgb[:,1:2],rgb[:,2:3]; Co=.5*(r-b);t=b+Co;Cg=.5*(g-t);Y=t+Cg
    H,W=Y.shape[-2:]; yy,xx=torch.meshgrid((torch.arange(H)+.5)/H*2-1,(torch.arange(W)+.5)/W*2-1,indexing='ij')
    cor=ss(.2,.92,((xx**2+yy**2)*.5).clamp(0,1))[None,None]
    roll=lambda x,dy,dx,p: F.pad(x,(p,p,p,p),mode='replicate')[...,p+dy:p+dy+H,p+dx:p+dx+W]
    U=(Y.clamp(min=0)+.012).sqrt(); h=max(.016,min(.095,eff*1.45))
    h2=h*h*(1+1.3*cor)*(1+.95*(1-ss(.03,.34,Y))); sU=0;sW=0;mW=torch.zeros_like(Y)
    for dy in range(-3,4):
        for dx in range(-3,4):
            if dx==0 and dy==0: continue
            R=roll(U,dy,dx,3); d=F.avg_pool2d(F.pad((U-R)**2,(1,1,1,1),mode='replicate'),3,1)*9
            w=torch.exp(-(d/(9*h2)+.025*(dx*dx+dy*dy))); mW=torch.maximum(mW,w); sU=sU+R*w; sW=sW+w
    wc=mW.clamp(min=.14); Y=(((sU+U*wc)/(sW+wc))**2-.012).clamp(min=0)
    k=[.0625,.25,.375,.25,.0625]
    for st,lm,cm,gm in [(1,.78,2.35,1.55),(2,.62,3.1,1.85),(4,.44,3.9,2.15)]:
        sh=1-ss(.02,.35,Y); sY=max(.006,min(.065,eff*lm))*(1+1.45*.75*cor)*(1+1.25*.65*sh)
        sG=max(.018,min(.11,eff*gm))*(1+.65*cor)*(1+.5*sh); sC=max(.025,min(.24,eff*cm))*(1+1.45*cor)*(1+1.25*sh)
        a=b2=c=e=f=q=0
        for i in range(5):
            for j in range(5):
                wS=k[i]*k[j];dy,dx=(i-2)*st,(j-2)*st; nY,nO,nG=[roll(z,dy,dx,8) for z in(Y,Co,Cg)]
                d2=(nY-Y)**2; w=wS*torch.exp(-d2/(2*(2.2*sY)**2)); a=a+nY*w;b2=b2+nY*nY*w;c=c+w
                w=wS*torch.exp(-d2/(2*sG**2)-((nO-Co)**2+(nG-Cg)**2)/(2*sC**2)); e=e+nO*w;f=f+nG*w;q=q+w
        mu=a/c;var=(b2/c-mu*mu).clamp(min=0);nv=sY**2;T=torch.minimum(sY*2.4,nv/((var-nv).clamp(min=0).sqrt().clamp(min=1e-4)))
        d=Y-mu; Y=(mu+torch.sign(d)*(d.abs()-T).clamp(min=0)).clamp(0,1);Co=e/q;Cg=f/q
    bl=.25*(roll(Y,0,1,1)+roll(Y,0,-1,1)+roll(Y,1,0,1)+roll(Y,-1,0,1));hp=Y-bl;ng=max(.012,min(.06,eff*1.35))
    Y=torch.where(Y>.05,(Y+hp*.24*ss(ng,ng*3.2,hp.abs())*ss(.05,.24,Y)*(1-ss(.86,.98,Y))).clamp(0,1),Y)
    t=Y-Cg; return torch.cat([t+Co,Y+Cg,t-Co],1).clamp(0,1)

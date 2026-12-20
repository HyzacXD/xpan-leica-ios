"""Compare denoisers on simulated night bursts (Kodak photos + held-out night HDRIs, neither used for training)."""
import sys,os,glob,math,numpy as np,torch,torch.nn.functional as F
import sim; from sim import *; from estim import lap; import train
from PIL import Image
torch.set_num_threads(int(os.environ.get("THREADS","12"))); CC=2e-3; OUT=WORK+'eval'; os.makedirs(OUT,exist_ok=True)
def fit(m,w):
    """port of IroNightDenoiseCore.estimateNoise"""
    g=1/max(1e-3,float(torch.quantile(m.mean(1).flatten()[::5],.995))); u=((m*g).clamp(min=0)+CC).sqrt()
    r=(lap(u,2)**2).mean(1,True); V=F.avg_pool2d(r,16)*F.avg_pool2d(w,16); y=F.avg_pool2d((u*u-CC).mean(1,True),16)
    k=(y>2e-4)&(y<.95)&(V>1e-9); y=y[k];v=V[k]*(y+CC); best=None; rho=1e-4
    while rho<4:
        z=(v/(y+rho)).log(); q=z.sort().values[int((len(z)-1)*.15)]; l=float(torch.where(z>q,.15*(z-q),.85*(q-z)).sum())
        if best is None or l<best[0]: best=(l,math.exp(q),rho)
        rho*=2
    return g,best[1],best[1]*best[2]
def neural(net,m,w,amount=1.,model=None):
    g,a,b=model or fit(m,w); u=((m*g).clamp(min=0)+CC).sqrt(); H,W=m.shape[-2:]
    uh=F.pixel_unshuffle(u,2); y=((uh*uh).mean(1,True)-CC).clamp(min=0); y=F.avg_pool2d(F.pad(y,(2,2,2,2),mode='replicate'),5,1)
    wm=-F.max_pool2d(-w,2); s=((a*y+b)/((y+CC)*wm.clamp(min=.05))).sqrt().clamp(max=.6)
    # mirrored halo, like the app
    p=24; uu=F.pad(uh,(12,)*4,mode='reflect'); 
    up=F.pad(u,(p,)*4,mode='symmetric') if False else torch.from_numpy(np.pad(u.numpy(),((0,0),(0,0),(p,p),(p,p)),mode='symmetric')); sp=F.pad(s,(12,)*4,mode='replicate')
    o=F.pixel_shuffle(net.model(torch.cat([F.pixel_unshuffle(up,2),sp],1)),2)[...,p:-p,p:-p]
    hl=((1.25-u)/.2).clamp(0,1); v=(u+(o-u)*amount*hl).clamp(min=0); return (v*v-CC).clamp(min=0)/g
q=lambda x:(x*255).round()/255
def edge(o,ref):  # residual noise in flat areas vs detail kept in textured areas
    L=lambda x:x.mean(1,True); k=lambda x:x-F.avg_pool2d(F.pad(x,(2,2,2,2),mode='reflect'),5,1); hr,ho=k(L(ref)),k(L(o)); e=F.avg_pool2d(hr**2,16); 
    flat=F.interpolate((e<=e.flatten().quantile(.2)).float(),scale_factor=16)[...,:hr.shape[2],:hr.shape[3]]>0; 
    d=(o-ref); f=float((d**2*flat).sum()/(3*flat.sum()))**.5*255; t=~flat; corr=float((hr*ho)[t].sum()/(hr*hr)[t].sum()); c=F.avg_pool2d(d,16); return f,corr,float(c.abs().mean())*255,float((c-c.mean(1,True)).abs().mean())*255
def scenes():
    for p in sorted(glob.glob(D+'kodak/*.png')): yield 'kodak',eotf(img(p))[...,:480,:480]
    for i in train.VAL:
        c=torch.from_numpy(np.asarray(train.A[i,:,60:540,700:1180]).astype(np.float32))[None]; yield 'hdri',c.clamp(0,1.3)
if __name__=='__main__':
    stock=sim.load(); ft=sim.load(sim.WORK+'iro_ft.pt'); R={}
    with torch.no_grad():
      for si,(kind,c) in enumerate(scenes()):
        for lvl,N,a,b in [('1 low  12fr',12,.002,2e-5),('2 mid   6fr',6,.006,1e-4),('3 high  3fr',3,.015,5e-4)]:
            y=c*.5; y=y*min(1.,.12/float(y.mean())); m,w=burst(y,N,a,b,ev=1.,seed=si); cl,_=burst(y,N,0,0,ev=1.,seed=si); G=tone_gain(y); T=lambda l:q(oetf(l*G)); ref=oetf(cl*G)
            t=T(m); nn=T(neural(ft,m,w)); C={'a merged, no denoise':t,'b classic after tone (v1.8.0)':classic(t,1600,N),
               'c stock FFDNet before tone':T(neural(stock,m,w)),'d OURS before tone':nn,'e OURS ignoring frame weights':T(neural(ft,m,w.mean().expand_as(w))),
               'f OURS + light classic .35':classic(nn,1600,N,.35),'g OURS amount .85':T(neural(ft,m,w,.85)),
               'h OURS net after tone, best sigma':max((ft(t,torch.full_like(w,s)).clamp(0,1) for s in(.02,.04,.07,.11,.16)),key=lambda o:psnr(o,ref))}
            for k,o in C.items(): R.setdefault(lvl,{}).setdefault(k,[]).append((psnr(q(o),ref),ssim(q(o),ref),*edge(o,ref)))
            if lvl[0]=='3' and si in(1,5,13,16) or lvl[0]=='2' and si==14:
                pic=torch.cat([C['a merged, no denoise'],C['b classic after tone (v1.8.0)'],nn,ref],3)[0,:,80:400]; Image.fromarray((pic.clamp(0,1)*255).byte().permute(1,2,0).numpy()).save(f'{OUT}/s{si}_{lvl[0]}.png')
    for l in sorted(R):
        print(l,'  (PSNR, SSIM, flat-area error /255, detail retained 1.0=all, 16px-average error /255, of which colour)')
        for k in sorted(R[l]): print('   %-36s %.2f  %.4f  %.2f  %.3f  %.2f  %.2f'%(k,*np.mean(R[l][k],0)))

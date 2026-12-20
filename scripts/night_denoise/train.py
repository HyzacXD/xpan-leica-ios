import torch,torch.nn.functional as F,numpy as np,math,time,copy,sys,os
import sim; from estim import lap
torch.set_num_threads(8); torch.manual_seed(0); rng=np.random.default_rng(0)
A=np.load(sim.WORK+'hdri.npy',mmap_mode='r'); order=np.random.default_rng(7).permutation(len(A)); VAL,TR=order[:8],order[8:]
CC=2e-3; P=128
KB=torch.tensor([[1,2,1],[2,4,2],[1,2,1]])/4.; KG=torch.tensor([[0,1,0],[1,4,1],[0,1,0]])/4.
def dm(m,malvar):
    H,W=m.shape[-2:]; R=torch.zeros(1,1,H,W);R[...,0::2,0::2]=1;B=torch.zeros(1,1,H,W);B[...,1::2,1::2]=1;G=1-R-B
    c=lambda x,k:F.conv2d(F.pad(x,(1,1,1,1),mode='reflect'),k[None,None])
    g=c(m[:,1:2]*G,KG)
    if not malvar: return torch.cat([c(m[:,:1]*R,KB),g,c(m[:,2:]*B,KB)],1)
    # gradient-corrected green, then colour-difference interpolation (close to a good commercial demosaic)
    mos=m[:,:1]*R+m[:,1:2]*G+m[:,2:]*B; p=F.pad(mos,(2,2,2,2),mode='reflect')
    lp=mos-.25*(p[...,2:-2,:-4]+p[...,2:-2,4:]+p[...,:-4,2:-2]+p[...,4:,2:-2]); g=torch.where(G>0,mos,g+lp*.5)
    return torch.cat([g+c((mos-g)*R,KB),g,g+c((mos-g)*B,KB)],1)
def warp(x,d,s,out):
    Bn=x.shape[0]; H,W=x.shape[-2:]; yy,xx=torch.meshgrid(torch.arange(out)+.5,torch.arange(out)+.5,indexing='ij')
    off=8; gx=(xx/s+off+d[0])/W*2-1; gy=(yy/s+off+d[1])/H*2-1
    return F.grid_sample(x,torch.stack([gx,gy],-1)[None].expand(Bn,-1,-1,-1).float(),mode=d[2],padding_mode='reflection',align_corners=False)
def batch(idx,bs=8,level=None):
    s=float(rng.choice([1.,.9,.73,.73,.73])); src=int(math.ceil(P/s))+18; src+=src%2; X=[]
    for _ in range(bs):
        i=idx[rng.integers(len(idx))]; y0=rng.integers(0,A.shape[2]-src); x0=rng.integers(0,A.shape[3]-src)
        c=torch.from_numpy(np.asarray(A[i,:,y0:y0+src,x0:x0+src]).astype(np.float32))
        if rng.random()<.5:c=c.flip(2)
        if rng.random()<.5:c=c.transpose(1,2)
        X.append(c)
    U=lambda lo,hi,n=1:torch.tensor(rng.uniform(lo,hi,(bs,n,1,1)),dtype=torch.float32)
    # random patch exposure so dark patches of night panoramas still carry signal
    y=torch.stack(X); m=y.mean((1,2,3),keepdim=True).clamp(min=1e-4); tgt=torch.exp(U(math.log(.01),math.log(.35))); y=(y*tgt/m).clamp(0,1.6)
    a=torch.exp(U(math.log(3e-4),math.log(.03))) if level is None else torch.full((bs,1,1,1),level); b=(a*U(.8,3))**2
    wb=torch.cat([U(1.4,2.4),torch.ones(bs,1,1,1),U(1.3,2.6)],1); mal=rng.random()<.7; N=int(rng.integers(1,15)); bb=b
    M=torch.ones(bs,1,P,P)
    if N>1 and rng.random()<.5:
        z=F.interpolate(torch.rand(bs,1,4,4),(P,P),mode='bicubic'); M=(1-.97*(z>rng.uniform(.4,.8)).float()); M=F.avg_pool2d(M,5,1,2)
    raw=y/wb; acc=0;cl=0;w=0;f0=dm(raw,mal)*wb
    for i in range(N):
        n=dm(raw+torch.randn_like(raw)*(a*raw+b).sqrt(),mal)*wb; d=(0,0,'bilinear') if i==0 else (float(rng.uniform(-1,1)),float(rng.uniform(-1,1)),'bilinear' if rng.random()<.6 else 'bicubic')
        f=warp(n,d,s,P).clamp(min=0); c=warp(f0,d,s,P).clamp(min=0); wt=torch.ones_like(M) if i==0 else M*float(rng.uniform(.4,1))
        acc=acc+f*wt; cl=cl+c*wt; w=w+wt
    x=acc/w; c=cl/w
    if rng.random()<.35: # mild chroma NR like CIRAWFilter colorNR 0.15
        l=x.mean(1,True); ch=x-l; x=(l+.6*ch+.4*F.avg_pool2d(F.pad(ch,(2,2,2,2),mode='reflect'),5,1)).clamp(min=0)
    u=(x+CC).sqrt(); uc=(c+CC).sqrt(); r=lap(u-uc,2)*w.sqrt()
    ys=F.avg_pool2d(F.pad(c.mean(1,True),(4,4,4,4),mode='reflect'),9,1); sh=((a*1.5*ys+b*3)/(ys+CC)).sqrt()
    k=(r/sh).pow(2).mean((1,2,3),keepdim=True).sqrt(); sig=k*sh/w.sqrt()*torch.exp(U(-.2,.2))
    return u,uc,sig.clamp(0,.6),w
if __name__=='__main__':
    net=sim.load(os.environ.get('INIT')).train(); ema=copy.deepcopy(net); opt=torch.optim.Adam(net.parameters(),2e-4); T=float(os.environ.get('MIN','70'))*60; t0=time.time(); i=0; L=[]
    vr=rng; rng=np.random.default_rng(99); torch.manual_seed(5); VB=[batch(VAL,8) for _ in range(8)]; rng=vr
    def lf(n):
        with torch.no_grad(): return float(np.mean([(F.avg_pool2d(n(u,s)-c,16)/(F.avg_pool2d(c,16)+.1)).abs().mean().item() for u,c,s,w in VB]))
    def val(n):
        with torch.no_grad(): o=[(F.mse_loss(n(u,s),c),F.mse_loss(u,c)) for u,c,s,w in VB]
        return (*(-10*math.log10(float(sum(x[j] for x in o))/len(o)) for j in(0,1)),lf(n))
    print('start val out/in dB',val(net),flush=True)
    while time.time()-t0<T:
        f=(time.time()-t0)/T
        for g in opt.param_groups: g['lr']=2e-4*min(1,(i+1)/100)*(.5+.5*math.cos(math.pi*f))+2e-6
        u,c,s,w=batch(TR); o=net(u,s); l=((o-c).abs()/(c+.15)).mean(); opt.zero_grad(); l.backward(); torch.nn.utils.clip_grad_norm_(net.parameters(),.5); opt.step(); i+=1; L.append(l.item())
        with torch.no_grad():
            d=min(.999,i/(i+10))
            for p,q in zip(ema.parameters(),net.parameters()): p.lerp_(q,1-d)
        if i%250==0: print(i,'%.0fs'%(time.time()-t0),'loss %.4f'%np.mean(L[-250:]),'val %.3f lf %.4f'%(lambda v:(v[0],v[2]))(val(ema)),flush=True); torch.save(ema.state_dict(),sim.WORK+os.environ.get('OUTW','iro_ft.pt'))
    torch.save(ema.state_dict(),sim.WORK+os.environ.get('OUTW','iro_ft.pt')); print('done',i,val(ema),flush=True)

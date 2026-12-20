import numpy as np,glob,os
WORK=os.environ.get('WORK','work').rstrip('/')+'/'; D=WORK
def rd(p):
    b=open(p,'rb').read(); i=b.index(b'\n\n')+2; e=b.index(b'\n',i); t=b[i:e].split(); H,W=int(t[1]),int(t[3]); a=np.frombuffer(b,np.uint8,offset=e+1); o=np.zeros((H,4,W),np.uint8); q=0
    if H>4096 or W>8192: raise ValueError('size')
    for y in range(H):
        assert a[q]==2 and a[q+1]==2; q+=4
        for c in range(4):
            x=0
            while x<W:
                n=int(a[q])
                if n>128: o[y,c,x:x+n-128]=a[q+1]; x+=n-128; q+=2
                else: o[y,c,x:x+n]=a[q+1:q+1+n]; x+=n; q+=1+n
    f=np.ldexp(1.0,o[:,3].astype(int)-136)[:,None]; return (o[:,:3]*f).astype(np.float32)
import multiprocessing as mp
def one(p):
    try: x=rd(p)
    except Exception as e: print(p,e); return None
    H=x.shape[0]; x=x[H//5:H*4//5].transpose(1,0,2); x=x/max(np.quantile(x[:,::3,::3],.99),1e-6); return np.minimum(x,8).astype(np.float16)
if __name__=='__main__':
    with mp.Pool(8) as p: r=[x for x in p.map(one,sorted(glob.glob(D+'hdri/*.hdr'))) if x is not None]
    r=[x for x in r if x.shape==r[0].shape]; a=np.stack(r); print(a.shape); np.save(D+'hdri.npy',a)

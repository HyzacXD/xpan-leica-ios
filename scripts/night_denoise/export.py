"""Write the app's weight blob, its self-check vector, and a reference stack for run_tests.sh."""
import sys,numpy as np,torch,sim,evaluate as ev
from sim import *
res,ref=sys.argv[1],sys.argv[2]; net=sim.load(sim.WORK+'iro_ft.pt')
blob=b''.join(p.detach().numpy().astype('<f2').tobytes() for p in net.parameters()); open(res+'/iro_night_denoise_f16.bin','wb').write(blob)
half=sim.load(sim.WORK+'iro_ft.pt')
with torch.no_grad():
    for p in half.parameters(): p.copy_(torch.from_numpy(p.numpy().astype('<f2').astype('<f4')))
    torch.manual_seed(3); yy,xx=torch.meshgrid(torch.arange(32.),torch.arange(32.),indexing='ij')
    x=torch.stack([.2+.6*xx/32,.3+.3*(yy>xx),.5-.3*yy/32])[None]; x=(x+torch.randn_like(x)*.06).clamp(min=0)
    i=torch.cat([F.pixel_unshuffle(x,2),.04+.04*torch.linspace(0,1,16).view(1,1,1,16).expand(1,1,16,16)],1); o=half.model(i)
    np.concatenate([i.numpy().ravel(),o.numpy().ravel()]).astype('<f4').tofile(res+'/iro_night_denoise_check.bin')
    c=eotf(img(D+'kodak/k01.png'))[...,:500,:700]; m,w=burst(c,4,.008,2e-4,ev=.2,seed=3)
    np.concatenate([(m*w).numpy().ravel(),w.numpy().ravel()]).astype('<f4').tofile(ref+'/stack.f32'); open(ref+'/stack.txt','w').write('700 500')
    if len(sys.argv)>3:   # compare the Swift result with untiled PyTorch
        s=torch.from_numpy(np.fromfile(ref+'/swift_out.f32','<f4').copy()).view(1,3,500,700); g,a,b=map(float,open(ref+'/model.txt').read().split())
        print('python fit',ev.fit(m,w),'swift fit',(g,a,b)); p=ev.neural(half,m,w,1.,(g,a,b)); d=((s*g+2e-3).sqrt()-(p*g+2e-3).sqrt()).abs()
        print('swift vs pytorch: max %.5f mean %.6f (VST units)'%(d.max(),d.mean())); cl,_=burst(c,4,0,0,ev=.2,seed=3); print('PSNR linear noisy %.2f  swift %.2f'%(psnr(m*g,cl*g),psnr(s*g,cl*g)))

import os, pickle, types, torch
WORK=os.environ.get('WORK','work').rstrip('/')+'/'; D=WORK
OK={('collections','OrderedDict'),('torch._utils','_rebuild_tensor_v2'),('torch._utils','_rebuild_tensor'),('torch','FloatStorage'),('torch','LongStorage')}
class U(pickle.Unpickler):
    def find_class(s,m,n):
        if (m,n) not in OK: raise pickle.UnpicklingError(f'blocked {m}.{n}')
        return super().find_class(m,n)
pm=types.ModuleType('rp'); pm.Unpickler=U; pm.load=lambda f,**k:U(f,**k).load(); pm.__name__='rp'
sd=torch.load(D+'ffdnet_color.pth',pickle_module=pm,weights_only=False,map_location='cpu')
for k,v in sd.items(): print(k,tuple(v.shape))
torch.save(dict(sd),D+'ffdnet_safe.pt')

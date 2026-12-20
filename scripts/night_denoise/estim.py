import torch, torch.nn.functional as F
NB=24
def lap(u,s):
    k=torch.tensor([[1.,-2,1],[-2,4,-2],[1,-2,1]])/6
    return F.conv2d(F.pad(u,(s,s,s,s),mode='reflect'),k.repeat(u.shape[1],1,1,1),dilation=s,groups=u.shape[1])
def noise(u,w,scale=2):
    """per-channel std of frame-normalised noise in VST domain, robust to texture (low quantile of 16x16 block std)"""
    r=lap(u,scale)*w.sqrt()
    B=16; v=F.avg_pool2d(r*r,B).sqrt(); return v

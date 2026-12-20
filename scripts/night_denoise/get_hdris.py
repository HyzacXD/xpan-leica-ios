import json,urllib.request,random,os,concurrent.futures as cf
D=os.environ.get('WORK','work').rstrip('/')+'/hdri/'; os.makedirs(D,exist_ok=True)
H={'User-Agent':'hdri-fetch/1.0'}
def j(u): return json.load(urllib.request.urlopen(urllib.request.Request(u,headers=H),timeout=60))
a=j('https://api.polyhaven.com/assets?t=hdris'); print(len(a))
night=[k for k,v in a.items() if 'night' in v['categories']]; rest=[k for k in a if k not in night]
random.seed(1); random.shuffle(night); random.shuffle(rest); pick=night[:45]+rest[:65]; print(len(night),len(pick))
def g(k):
    try:
        u=j(f'https://api.polyhaven.com/files/{k}')['hdri']['2k']['hdr']['url']
        d=urllib.request.urlopen(urllib.request.Request(u,headers=H),timeout=120).read()
        if os.path.basename(k)!=k: return 0
        open(D+k+'.hdr','wb').write(d); return len(d)
    except Exception as e: return 0
with cf.ThreadPoolExecutor(4) as e: r=list(e.map(g,pick))
print(sum(x>0 for x in r),sum(r)/1e6,'MB')

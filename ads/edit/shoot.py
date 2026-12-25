import sys,base64,subprocess,time
from playwright.sync_api import sync_playwright
ad,o,mode=sys.argv[1:4]; paste=open('paste.txt').read().strip()
with sync_playwright() as p:
    b=p.chromium.launch(channel='chrome',args=['--disable-gpu-vsync']); pg=b.new_page(viewport={'width':800,'height':600}); pg.on('pageerror',lambda e:print('ERR',e)); pg.on('console',lambda m:print('LOG',m.text) if m.type=='error' else None)
    pg.goto(f'http://127.0.0.1:8123/ad.html?ad={ad}&o={o}&paste={paste}'); pg.evaluate('ready')
    get=lambda t,q=.93:base64.b64decode(pg.evaluate('([t,q])=>draw(t,q)',[t,q]).split(',')[1])
    if mode=='stills':
        for t in sys.argv[4:]: open(f'st-{ad}-{o}-{float(t):05.2f}.jpg','wb').write(get(float(t)))
    else:
        dur=float(sys.argv[4]); START=int(sys.argv[5]) if len(sys.argv)>5 else 0; n=round(dur*30); out=f'v-{ad}-{o}'+('-end' if START else '')
        ff=subprocess.Popen(['ffmpeg','-loglevel','error','-y','-f','image2pipe','-framerate','30','-c:v','mjpeg','-i','-','-c:v','libx264','-preset','veryfast','-crf','18','-pix_fmt','yuv420p','-movflags','+faststart',out+'.part.mp4'],stdin=subprocess.PIPE); t0=time.time()
        for i in range(START,n):
            ff.stdin.write(get(i/30))
        ff.stdin.close(); assert ff.wait()==0; import os; os.rename(out+'.part.mp4',out+'.mp4'); print(out,n,round(time.time()-t0),'s')
    b.close()

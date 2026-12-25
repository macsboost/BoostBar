import numpy as np, sys
from scipy.signal import butter, sosfilt, fftconvolve
from scipy.io import wavfile
SR=48000; rng=np.random.default_rng(3)
f=lambda m:440*2**((m-69)/12)
def flt(x,fc,k='low',o=2): return sosfilt(butter(o,np.clip(np.array(fc)/(SR/2),1e-4,.98),k,output='sos'),x)
def saw(fr,n,ph=0):
    t=np.arange(n)/SR; p=(fr*t+ph)%1; dt=fr/SR; y=2*p-1            # polyBLEP: clean highs
    a=p<dt; y[a]-=(2*p[a]/dt-(p[a]/dt)**2-1); b=p>1-dt; q=(p[b]-1)/dt; y[b]-=q*q+2*q+1; return y
def env(n,a,d,s,r,hold):
    t=np.arange(n)/SR; e=np.where(t<a,t/a,s+(1-s)*np.exp(-(t-a)/d)); return e*np.where(t>hold,np.exp(-(t-hold)/r),1)
def song(bpm,bars,prog,hook,brk,key=0):
    beat=60/bpm; bar=4*beat; N=int((bars*bar+3)*SR); L=lambda:np.zeros((N,2))
    drums,bass,chords,lead,fx=L(),L(),L(),L(),L()
    def add(b,x,t,g=1,pan=0):
        i=int(t*SR); 
        if i>=N or i<0: return
        x=x[:N-i]; b[i:i+len(x),0]+=x*g*np.cos((pan+1)*np.pi/4)*1.414; b[i:i+len(x),1]+=x*g*np.sin((pan+1)*np.pi/4)*1.414
    n=int(.35*SR); t=np.arange(n)/SR
    kick=np.sin(2*np.pi*(48*t+ (170/38)*(1-np.exp(-t*38))))*np.exp(-t*9)+.35*rng.normal(size=n)*np.exp(-t*400); kick=np.tanh(kick*1.7)
    n=int(.3*SR); t=np.arange(n)/SR; nz=rng.normal(size=n)
    clap=flt(nz,[900,6500],'band')*(np.exp(-t*24)+.7*np.exp(-np.abs(t-.012)*350)+.7*np.exp(-np.abs(t-.024)*350)); snare=clap+.5*np.sin(2*np.pi*190*t)*np.exp(-t*28)
    n=int(.06*SR); t2=np.arange(n)/SR; hat=flt(rng.normal(size=n),8000,'high')*np.exp(-t2*75); n=int(.25*SR); t3=np.arange(n)/SR; oh=flt(rng.normal(size=n),7500,'high')*np.exp(-t3*14)
    full=[b for b in range(bars) if b>=2 and b not in brk and b<bars-1]
    for b in range(bars):
        T=b*bar; root,q=prog[b%len(prog)]; root+=key; tones=[0,4,7,12] if q=='M' else [0,3,7,12]
        on=b in full; last=b==bars-1
        if on:
            for k in range(4): add(drums,kick,T+k*beat,.95)
            add(drums,kick,T+3.5*beat,.6) if b%4==3 else None
            for k in (1,3): add(drums,snare,T+k*beat,.42)
            for k in range(8): add(drums,oh if k%2 else hat,T+k*beat/2,.13 if k%2 else .1,.25)
            for k in range(16): add(drums,hat,T+k*beat/4,.045 if k%2 else .02,-.3)
            for k,(o,l) in enumerate([(0,.75),(0,.5),(12,.5),(0,.75),(7,.5),(12,.5),(0,.5)]):   # rolling funk bass
                s=[0,.75,1.5,2,2.75,3.25,3.5][k]; n=int(l*beat*SR*.95); fr=f(root-24+o)
                x=flt(saw(fr,n)+.6*np.sign(np.sin(2*np.pi*fr*np.arange(n)/SR)),900+500*(k%2))*env(n,.004,.12,.55,.03,l*beat*.8)+.5*np.sin(2*np.pi*fr*np.arange(n)/SR)*env(n,.005,.4,.7,.03,l*beat*.8)
                add(bass,np.tanh(x*1.3),T+s*beat,.36)
        elif b in brk or b<2:
            for k in (range(0,4,2) if b<2 else range(4)): add(drums,clap,T+(k+.0)*beat,.14) if k%2 else None
            for k in range(8): add(drums,hat,T+k*beat/2,.06,.2)
            n=int(bar*SR); add(bass,np.sin(2*np.pi*f(root-24)*np.arange(n)/SR)*env(n,.02,1,.7,.1,bar*.85),T,.28)
        # wide chord stabs
        hits=[0,.75,1.5,2.5,3.25] if on else [0]
        for s in hits:
            n=int((.42*beat if on else bar)*SR)
            for ti,iv in enumerate(tones):
                fr=f(root+iv)
                for d,pan in ((-.11,-.8),(-.04,-.3),(.05,.3),(.12,.8)):
                    x=saw(fr*2**(d/12),n,rng.random())*env(n,.004 if on else .15,.16 if on else 2,.3 if on else .7,.05,n/SR*.8); add(chords,flt(x,3800 if on else 1500),T+s*beat,.045 if on else .035,pan)
        # the hook: a bright pluck, doubled an octave up in the drops
        if not last:
            for (s,m,l) in hook[b%len(hook)]:
                n=int((l*beat+.25)*SR); fr=f(m+key); t=np.arange(n)/SR
                x=(saw(fr,n)+saw(fr*1.004,n,.3)+.6*np.sin(2*np.pi*2*fr*t)); c=.35+.65*np.exp(-t*9)
                x=(flt(x,1400)*(1-c)+flt(x,5200)*c)*env(n,.003,.18,.35,.07,l*beat*.85)
                if b>=1: add(lead,x,T+s*beat,.15 if on else .1)
                if on and b>=2: add(lead,np.sin(2*np.pi*2*fr*t)*np.exp(-t*7),T+s*beat,.1,.3)
        if last:                                      # one big final hit
            for iv in (-24,-12,0,4 if q=='M' else 3,7,12,16 if q=='M' else 15,19):
                n=int(2.8*SR); fr=f(root+iv); x=(saw(fr,n)+saw(fr*1.005,n,.4))*np.exp(-np.arange(n)/SR*1.5); add(chords,flt(x,4500),T,.12,rng.uniform(-.5,.5))
            add(drums,kick,T,1.1); n=int(2.5*SR); add(drums,flt(rng.normal(size=n),5000,'high')*np.exp(-np.arange(n)/SR*2.2),T,.16)
    for b in [2]+[max(brk)+1 if brk else 2]:          # risers and crashes into each drop
        n=int(bar*SR*1.0); t=np.arange(n)/SR; r=rng.normal(size=n); out=np.zeros(n); K=24
        for i in range(K):
            a,z=i*n//K,(i+1)*n//K; out[a:z]=flt(r,[400+i*180,1200+i*380],'band')[a:z]
        add(fx,out*(t/bar)**2,(b-1)*bar,.35); n=int(2*SR); add(fx,flt(rng.normal(size=n),4500,'high')*np.exp(-np.arange(n)/SR*2.6),b*bar,.2)
        for k in range(8): add(drums,snare,(b-1)*bar+bar/2+k*beat/4,.1+.03*k)
    duck=np.ones(N); 
    for b in full:
        for k in range(4):
            i=int((b*bar+k*beat)*SR); n=int(.24*SR); duck[i:i+n]=np.minimum(duck[i:i+n],.35+.65*np.linspace(0,1,n)**1.4)
    duck=duck[:,None]
    def verb(x,s=1.3,g=.18):
        n=int(s*SR); ir=np.stack([flt(rng.normal(size=n),5000)*np.exp(-np.arange(n)/SR*4.5) for _ in (0,1)],1); ir/=np.sqrt((ir**2).sum(0)); return x+g*np.stack([fftconvolve(x[:,c],ir[:,c])[:N] for c in (0,1)],1)
    d=int(.75*beat*SR); echo=lead.copy(); echo[d:]+=.32*lead[:-d][:,::-1]; echo[2*d:]+=.13*lead[:-2*d]
    m=drums+bass*(.25+.75*duck)+verb(chords,1.4,.25)*duck+verb(echo,1.6,.22)*(.4+.6*duck)+fx
    m=np.stack([flt(m[:,c],28,'high') for c in (0,1)],1); m=np.tanh(m*1.25/np.percentile(np.abs(m),99.7)*.8); return (m/np.abs(m).max()*.89).astype(np.float32),bar
# hooks: (beat, note, length); four bars each
A=[[(0,76,.5),(.75,76,.5),(1.5,79,.5),(2,76,.75),(3,74,.5),(3.5,72,.5)],[(0,72,.5),(.75,72,.5),(1.5,76,.5),(2,81,1),(3.25,79,.5)],
   [(0,79,.5),(.75,79,.5),(1.5,84,.5),(2,79,.75),(3,76,.5),(3.5,74,.5)],[(0,74,.5),(.75,74,.5),(1.5,79,.5),(2,83,1),(3.25,81,.25),(3.5,79,.5)]]
B=[[(0,81,.5),(.5,84,.5),(1.5,83,.5),(2,81,.5),(2.75,76,.75)],[(0,77,.5),(.5,81,.5),(1.5,79,.5),(2,77,.5),(2.75,72,.75)],
   [(0,79,.5),(.5,84,.5),(1.5,83,.5),(2,79,.5),(2.75,76,.75)],[(0,79,.5),(.5,83,.5),(1.5,86,.5),(2,83,.5),(2.75,79,.5),(3.5,83,.5)]]
P=[(57,'m'),(53,'M'),(60,'M'),(55,'M')]
if __name__=='__main__':
    for name,bpm,bars,h,brk,key in (('photo',128,22,A,[12,13],0),('big',136,22,B,[10,11],2)):
        m,bar=song(bpm,bars,P,h,brk,key); wavfile.write(f'music-{name}.wav',SR,m); print(name,len(m)/SR,'bar',bar,[round(float(np.sqrt((m[int(b*bar*SR):int((b+1)*bar*SR)]**2).mean())),2) for b in range(bars)])

import numpy as np, wave
from scipy.signal import butter,sosfilt
SR=48000; rng=np.random.default_rng(3)
def bp(x,a,b): return sosfilt(butter(2,[a,b],'band',fs=SR,output='sos'),x)
def whoosh(d=.8,a=300,b=5000):
    n=int(d*SR);t=np.linspace(0,1,n);x=rng.standard_normal(n);k=8;o=np.zeros(n)
    for i in range(k):
        f=a*(b/a)**(i/(k-1)); o+=bp(x,f*.75,min(f*1.3,20000))*np.exp(-((t-(i+.5)/k)/.14)**2)
    return o/np.abs(o).max()*np.sin(np.pi*t)**.5
def click():
    n=int(.06*SR);t=np.arange(n)/SR;return np.sin(2*np.pi*1900*t)*np.exp(-t*110)+.5*rng.standard_normal(n)*np.exp(-t*500)
def ding(fs=(1318.5,1976,2637)):
    n=int(1.1*SR);t=np.arange(n)/SR;o=np.zeros(n)
    for i,f in enumerate(fs):
        u=np.maximum(t-i*.07,0);o+=(t>=i*.07)*np.sin(2*np.pi*f*u)*np.exp(-u*6)
    return o/2.4
def boom():
    n=int(1.2*SR);t=np.arange(n)/SR;o=np.sin(2*np.pi*(45*t+22*(1-np.exp(-t*14))/1.4))*np.exp(-t*4);c=bp(rng.standard_normal(n),400,9000)*np.exp(-t*7);return .8*o+.35*c/np.abs(c).max()*1.0
def zap():
    n=int(.35*SR);t=np.arange(n)/SR;x=bp(rng.standard_normal(n),1500,12000)*(rng.random(n//600+1).repeat(600)[:n]>.4);return x/np.abs(x).max()*np.exp(-t*9)
def pop(f=700):
    n=int(.12*SR);t=np.arange(n)/SR;return np.sin(2*np.pi*(f*t+900*t*t))*np.exp(-t*32)
def build(name,bar,dur,ev):
    o=np.zeros((int(dur*SR),2))
    for t,x,g,p in ev:
        i=int(t*SR)
        if i>=len(o) or i<0: continue
        x=x[:len(o)-i]*g; q=(p+1)*np.pi/4; o[i:i+len(x),0]+=x*np.cos(q)*1.2;o[i:i+len(x),1]+=x*np.sin(q)*1.2
    o=np.clip(o,-1,1); w=wave.open(name,'wb');w.setnchannels(2);w.setsampwidth(2);w.setframerate(SR);w.writeframes((o*32000).astype('<i2').tobytes());w.close()
b=240/128;B=lambda n:n*b
E=[(0.05,boom(),.5,0),(B(.5),boom(),.35,0),(B(1),boom(),.4,0),(B(2)-.5,whoosh(.6),.35,0),(B(2),boom(),.7,0),(B(2),zap(),.35,0),(B(3),pop(),.4,-.4),(B(3.5),pop(900),.4,.4),
(B(4)-.2,whoosh(.5),.3,0),(B(4)+.75,click(),.55,-.4),(B(5),whoosh(B(1)),.42,0),(B(6),ding(),.4,.4),(B(6)+.12,boom(),.35,.3),
(B(8)-.2,whoosh(.5),.3,0),(B(8.45),click(),.6,.4),(B(9.3),click(),.6,.4),(B(9.5),whoosh(B(1)),.42,0),(B(10),pop(),.35,0),(B(10.62),ding(),.4,-.3),(B(10.9),boom(),.4,-.2),
(B(12)-.2,whoosh(.5),.3,0)]+[(x+.2,pop(800+i*120),.4,0) for i,x in enumerate([B(12)+.15,B(13),B(14)])]+[(B(15)-.7,whoosh(.7),.4,0),(B(15),boom(),.7,0),(B(15),zap(),.35,0)]+[(B(15)+.9+i*.12,pop(600+90*i),.28,0) for i in range(4)]+[(B(15)+1.6,pop(500),.3,0),(B(15)+2.2,ding(),.35,0)]
build('sfx-photo.wav',b,44.2,E)
c=240/136;C=lambda n:n*c
E=[(.05,boom(),.6,0)]+[(i*.12,click(),.18,0) for i in range(1,23)]+[(C(1.6),boom(),.4,0),(C(2)-.5,whoosh(.6),.35,0),(C(2),boom(),.7,0),(C(2),zap(),.35,0),(C(3),pop(),.35,0),
(C(4)-.2,whoosh(.5),.3,0),(C(4.45),click(),.6,.4),(C(5.6),click(),.6,.4),(C(6)-.2,whoosh(.5),.35,0),(C(6)+.3,pop(),.35,0)]
E+=[(C(6)+i*.58,whoosh(.7,500,6000),.16,.2) for i in range(11)]+[(C(6)+7.1,ding(),.38,0),(C(11.5)-.2,whoosh(.5),.3,0),(C(12)-.6,whoosh(.6),.35,0),(C(12),boom(),.7,0),(C(12),zap(),.3,0),(C(12)+.2,ding(),.4,-.2),(C(12)+.55,boom(),.4,0),(C(14)-.2,whoosh(.5),.3,0)]
E+=[(x+.2,pop(800+i*120),.4,0) for i,x in enumerate([C(14)+.05,C(14.5),C(15)])]+[(C(16)-.7,whoosh(.7),.4,0),(C(16),boom(),.7,0),(C(16),zap(),.35,0)]+[(C(16)+.9+i*.12,pop(600+90*i),.28,0) for i in range(4)]+[(C(16)+1.6,pop(500),.3,0),(C(16)+2.2,ding(),.35,0)]
build('sfx-big.wav',c,41.8,E)

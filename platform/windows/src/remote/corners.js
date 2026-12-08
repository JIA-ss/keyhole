// A Mac capture is an opaque rectangle, even when the target window is rounded.
// Only fit an outer contour when all four corners agree. Square, masked and
// ambiguous pictures stay rectangular. No image bytes cross the native bridge.
(() => {
  if (top !== self || location.pathname !== '/' || !['https:', 'http:'].includes(location.protocol)) return;
  function median(a) { return a.sort((x,y) => x-y)[Math.floor(a.length/2)]; }

  function detect(canvas, k) {
    const side = Math.min(96, Math.floor(Math.min(canvas.width, canvas.height) / 4));
    if (side < 24) return null;
    const scratch = document.createElement('canvas');
    scratch.width = 4*side; scratch.height = side;
    const ctx = scratch.getContext('2d', { willReadFrequently: true });
    for (let i=0; i<4; ++i) {
      ctx.drawImage(canvas, i&1 ? canvas.width-side : 0, i&2 ? canvas.height-side : 0,
        side, side, i*side, 0, side, side);
    }
    const pixels = ctx.getImageData(0,0,scratch.width,side).data;
    const shapes = [];
    for (let i=0; i<4; ++i) {
      const index = (x,y) => 4*((i&2 ? side-1-y : y)*scratch.width + i*side + (i&1 ? side-1-x : x));
      const p=index(0,0), channels=[pixels[p],pixels[p+1],pixels[p+2]];
      if (Math.max(...channels)>48 || Math.max(...channels)-Math.min(...channels)>12) return null;
      // CaptureEngine uses a dark neutral matte. Allow for the encoded shadow and
      // ringing at the border, then follow the first brighter rim or window fill.
      const edge = (at, vertical) => {
        for (let n=0; n<side; ++n) {
          const p = index(vertical ? at : n, vertical ? n : at);
          if (Math.max(pixels[p],pixels[p+1],pixels[p+2]) >= 54) return n;
        }
        return side;
      };
      const ends=[side-4,side-8,side-12];
      const xs=ends.map(y=>edge(y,false)), ys=ends.map(x=>edge(x,true));
      if (Math.max(...xs)-Math.min(...xs)>2 || Math.max(...ys)-Math.min(...ys)>2) return null;
      const x=median(xs), y=median(ys);
      // StagePlanner rounds to eight Mac points. A larger "margin" could be
      // the application's content or the gap between two target windows.
      if (Math.max(x,y)>Math.ceil(8*k)+2) return null;
      let best=Infinity, radius=0;
      for (let r=6; r<=Math.min(64,side-15-Math.max(x,y)); r++) {
        let score=0, shifted=0, worst=0;
        for (const t of [0.03,.11,.22,.36,.55,.75]) {
          const d=Math.max(1,Math.round(t*r));
          const expected=r-Math.sqrt(r*r-(r-d)*(r-d));
          for (const actual of [edge(y+d,false)-x,edge(x+d,true)-y]) {
            const err=Math.abs(actual-expected);
            score+=err; worst=Math.max(worst,err);
            if (actual>=Math.max(2,.15*r)) shifted++;
          }
        }
        if (shifted>=4 && worst<=Math.max(3,.15*r) && score/12<best) { best=score/12; radius=r; }
      }
      if (!radius || best>Math.max(1.5,.075*radius)) return null;
      shapes.push({x,y,radius});
    }
    const [tl,tr,bl,br]=shapes, radii=shapes.map(s=>s.radius), r=Math.min(...radii);
    if (Math.max(...radii)-r>Math.max(3,.25*r) || Math.abs(tl.x-bl.x)>2 ||
        Math.abs(tr.x-br.x)>2 || Math.abs(tl.y-tr.y)>2 || Math.abs(bl.y-br.y)>2) return null;
    // Keep one source pixel of the rim and choose the gentlest fitted curve.
    const insets = [Math.min(tl.x,bl.x), Math.min(tl.y,tr.y), Math.min(tr.x,br.x), Math.min(bl.y,br.y)]
      .map(n => Math.max(0,n-1));
    // A popup can protrude into a straight margin between two rounded corners.
    // Check the discarded strips before trimming anything along those edges.
    const [left,top,right,bottom] = insets;
    for (const [x,y,w,h] of [
      [0,0,left,canvas.height], [0,0,canvas.width,top],
      [canvas.width-right,0,right,canvas.height], [0,canvas.height-bottom,canvas.width,bottom],
    ]) {
      if (!w || !h) continue;
      scratch.width = w;
      scratch.height = h;
      ctx.drawImage(canvas,x,y,w,h,0,0,w,h);
      const band = ctx.getImageData(0,0,w,h).data;
      for (let p = 0; p < band.length; p += 4) {
        const hi = Math.max(band[p],band[p+1],band[p+2]);
        // The frame's 4:2:0 chroma can bleed a few pixels beyond a coloured rim.
        if (hi > 48 || hi - Math.min(band[p],band[p+1],band[p+2]) > 28) return null;
      }
    }
    return [...insets,Math.max(0,r-1)];
  }

  addEventListener('DOMContentLoaded', () => {
    const canvas=document.getElementById('screen'), viewport=document.getElementById('viewport'),
      toolbar=document.getElementById('toolbar');
    if (!canvas || !viewport || !toolbar) return;
    let signature='', shape=null, sent='', timer;
    const post = message => {
      if (sent!==message) { sent=message; window.ipc.postMessage(message); }
    };
    function update() {
      const viewer=window.__keyhole, rect=canvas.getBoundingClientRect();
      if (document.hidden || !viewer?.connected || !viewer.stats?.drawn || viewer.app?.masked ||
          !toolbar.hidden || viewport.classList.contains('scroll') ||
          Math.abs(rect.x)>1 || Math.abs(rect.y)>1 ||
          Math.abs(rect.width-innerWidth)>1.5 || Math.abs(rect.height-innerHeight)>1.5) {
        signature=''; post('corners:clear'); return;
      }
      const key=[viewer.geomId,canvas.width,canvas.height].join('/');
      if (key!==signature) {
        signature=key;
        try { shape=detect(canvas,canvas.width/(viewer.app.layout.geom?.w || canvas.width)); }
        catch { shape=null; }
      }
      if (!shape) { post('corners:clear'); return; }
      const sx=rect.width/canvas.width, sy=rect.height/canvas.height;
      const [l,t,r,b,rad]=shape;
      const params=[Math.round(l*sx),Math.round(t*sy),Math.round(r*sx),Math.round(b*sy),
        Math.round(rad*Math.min(sx,sy)),innerWidth,innerHeight];
      post('corners:'+params.join(','));
    }
    function schedule() {
      if (timer) return;
      timer = setTimeout(() => { timer = null; update(); }, 100);
    }
    new ResizeObserver(schedule).observe(viewport);
    new MutationObserver(schedule).observe(canvas,{attributes:true,attributeFilter:['width','height','style']});
    new MutationObserver(schedule).observe(toolbar,{attributes:true,attributeFilter:['hidden']});
    // The first decoded frame hides this element. The status is updated on reconnect.
    // setPlaceholder(false) may run for every decoded frame, even when the
    // attribute already exists. Only schedule work when its geometry or state changes.
    const placeholder = document.getElementById('placeholder');
    if (placeholder) {
      let lastFrame;
      new MutationObserver(() => {
        const viewer = window.__keyhole;
        const state = [placeholder.hidden,viewer?.geomId,viewer?.app.masked].join('/');
        if (state !== lastFrame) { lastFrame = state; schedule(); }
      }).observe(placeholder,{attributes:true,attributeFilter:['hidden']});
    }
    for (const id of ['status','banners']) {
      const el=document.getElementById(id);
      if (el) new MutationObserver(schedule).observe(el,{attributes:true,childList:true,subtree:true});
    }
    document.addEventListener('visibilitychange',schedule);
    schedule();
  }, {once:true});
})();

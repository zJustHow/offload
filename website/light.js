/* Light, drawn with WebGL into each <canvas class="light" data-light="…">. Every light is the hero's: a block that
   glows, drawn small (a quarter of the pixels across) into a texture, then seen through ribbed glass. The block takes
   its colors from one ramp, deep blue to near white, that moves slowly across its faces and is raised to a high power,
   so most of it is a deep blue and the ramp's top burns; a lamp at its top left lights it. Each rib of the glass is a
   small curved lens, so it shows its own shifted, squeezed slice of the block. Through the glass, each pixel looks at a
   slightly random angle (so edges break into specks), the view is smeared a little along the ribs, red and blue bend
   apart, and the glass warps slowly. Last comes grain by brightness: none in the dark, most in the midtones. The block
   grows in the first time a light is seen, turns a little with the pointer, and keeps moving while it is on screen. The
   look follows raycast.com's hero; the code is our own.
   - hero: the whole glass.
   - the others: one of its ribs, the stripe that grows out of a thin line along the rib's edge, laid along a line (the
     stats and the footer; mirrored, so it spreads both ways) or round the inside of a box's rounded edge (the feature
     preview, the model card and the download panel), and spreading away from it.
   One frame is drawn for reduced motion; lights off screen are not drawn. */
(() => {
  'use strict';

  // The ramp, dark to bright: deep blue, Lumen's sky, near white.
  const RAMP = [[20, 50, 190], [120, 196, 255], [236, 252, 255]];

  /* The glass: ribs a tenth of its height wide (`count` to its height), their normal at `angle` degrees (0 = right,
     90 = down); `curvature` of each rib's face, `ior` and `thickness` (rib widths) set how far it bends what is behind
     it; `aberration` is how far red and blue part (of that bend), `scatter` how far each pixel's view strays and
     `streak` how far it is smeared along the rib (rib widths), `distortion` how far the slow warp moves things. */
  const RIBS = {
    count: 10.1, angle: 138, curvature: 1, ior: 1.48, thickness: 2, aberration: 1.1, scatter: .2, streak: .25,
    distortion: 1.75,
  };
  // The hero's width to its height, for the glass a stripe is cut from.
  const ASPECT = 1.8;
  /* The stripe the other lights show, on the hero's glass in rib widths from the block's middle: the edge it grows from
     (the edge between the second and third ribs below the middle), and how far along that rib its light reaches either
     side of where it swells most. */
  const STRIPE = { edge: 3, reach: 4.2 };
  /* A line's two halves are not mirror images: the half below it is `below` as wide as the half above, and leans along
     the line by `lean` of the stripe's half length at its far side. Both begin `inset` of the rib's width in from its
     edge, where the light breaks up into a dark seam, so they meet without one. */
  const HALVES = { below: .84, lean: .1, inset: .07 };

  /* Lines: `line` is where the line runs across the canvas, through the middle of an element (`el`) or at a fraction of
     the canvas's height (`at`); the stripe swells most at the canvas's centre. Rims run round the inside of the
     canvas's edge, rounded as the element that holds it, and the stripe swells most `at` a fraction of the way round,
     clockwise from the middle of the top. `length` is how far the stripe reaches either side of there, as a fraction of
     the canvas's width. `spread` is the width of the stripe's rib, which its light almost fills where it swells, in
     pixels at a 1440 px wide layout (scaled with the page). */
  const PRESETS = {
    hero: { hero: true },
    // Through the middle of the stats, spreading up and down over all three.
    horizon: { line: { el: '.stats span:nth-child(2)' }, length: .42, spread: 170 },
    // Along the footer's top border, spreading down into it (so as narrow as the half below a line).
    footer: { line: { at: 0 }, length: .5, spread: 155 },
    // Round the edges of the interactive demo, the built-in model card and the download panel.
    // Each swells at the middle of its top.
    band: { rim: { at: 0 }, length: 1, spread: 70 },
    card: { rim: { at: 0 }, length: 1, spread: 50 },
    cta: { rim: { at: 0 }, length: .55, spread: 90 },
  };

  const HEAD = `
    #ifdef GL_FRAGMENT_PRECISION_HIGH
    precision highp float;
    #else
    precision mediump float;
    #endif
    float hash(vec2 p) {
      vec3 q = fract(vec3(p.xyx) * .1031);
      q += dot(q, q.yzx + 33.33);
      return fract((q.x + q.y) * q.z);
    }`;

  const VERT = `
    attribute vec2 a;
    void main() { gl_Position = vec4(a, 0., 1.); }`;

  // The block, into a texture a quarter of the glass's size. Colors are stored as their square roots, so the dark end
  // keeps its steps in 8 bits.
  const SCENE = `${HEAD}
    uniform vec2 uSize;           // the texture's, px
    uniform vec2 uScale;          // the slope of the eye's ray per texture px
    uniform mat3 uTurn;           // from the world to the block's space
    uniform float uPhase;
    uniform float uExtent;        // half-width of the growing cube, in world units
    uniform vec3 uLamp;           // from the block's centre, in world units
    uniform vec3 uRamp[3];

    // A place on the ramp for each point of a face, 0 to 1: two moving waves and a ring whose centre wanders.
    float wave(vec2 face, float ph) {
      vec2 ring = face * .3 - .5 + vec2(cos(ph), sin(ph * .5));
      float crossWave = cos(face.x * cos(ph) + face.y * 5. * sin(ph) + ph);
      return .5 + (cos(face.x * 3. + ph) + crossWave +
                   sin(sqrt(dot(ring, ring) + 1.) * 20. + ph)) / 6.;
    }

    // Raised to a high power, so most of the light is a deep blue and the ramp's top burns. This is linear light: the
    // glass converts it to display RGB after refracting it.
    vec3 ramp(float v) {
      vec3 c = mix(mix(uRamp[0], uRamp[1], clamp(v * 2., 0., 1.)), uRamp[2], clamp(v * 2. - 1., 0., 1.));
      return pow(c, vec3(6.6));
    }

    void main() {
      // The block sits at the centre of the texture.
      vec2 p = vec2(gl_FragCoord.x, uSize.y - gl_FragCoord.y);
      vec2 q = (p - .5 * uSize) * uScale;
      // The eye's ray, in the block's space, where the block is a cube from -1 to 1.
      vec3 ro = uTurn * vec3(0., 0., 25.54 / uExtent);
      vec3 rd = uTurn * normalize(vec3(q.x, -q.y, -1.));
      rd = mix(rd, vec3(1e-5), step(abs(rd), vec3(1e-5)));
      vec3 t0 = (-1. - ro) / rd, t1 = (1. - ro) / rd;
      vec3 lo = min(t0, t1), hi = max(t0, t1);
      float near = max(max(lo.x, lo.y), lo.z);
      float far = min(min(hi.x, hi.y), hi.z);
      vec3 color = vec3(0.);
      if (near < far && near > 0.) {
        vec3 h = ro + rd * near;
        vec3 a = abs(h);
        vec3 n;
        vec2 uv;
        if (a.x >= a.y && a.x >= a.z) { n = vec3(sign(h.x), 0., 0.); uv = vec2(-h.z * sign(h.x), h.y); }
        else if (a.y >= a.z) { n = vec3(0., sign(h.y), 0.); uv = vec2(h.x, -h.z * sign(h.y)); }
        else { n = vec3(0., 0., sign(h.z)); uv = vec2(h.x * sign(h.z), h.y); }
        // The face, in the frame the reference uses.
        vec2 f = uv * .5 + .5;
        float v = wave((vec2(f.x, 1. - f.y) * vec2(1024. / 1200., 1024. / 969.) - .5) * .99 + .5, uPhase);
        // Lit by the lamp, falling off with distance.
        vec3 l = uTurn * uLamp - h * uExtent;
        float lit = .25 + 3.9 * max(dot(n, normalize(l)), 0.) / (1. + dot(l,l) / 49.);
        color = ramp(v) * lit;
      }
      gl_FragColor = vec4(sqrt(clamp(color, 0., 1.)), 1.);
    }`;

  // The block's texture, through the glass: two refractions per cylindrical rib, followed by the air gap to the block.
  // Pixel coordinates on the glass are centered and increase downwards, as on the reference canvas. A stripe (STRIPE)
  // finds where each of its canvas's pixels lies on its rib of the glass, along a line or round a rim (RIM).
  const GLASS = `${HEAD}
    uniform sampler2D uScene;
    uniform vec2 uSize;           // the glass's, px
    uniform vec4 uGlass;          // rib normal x, y; rib width, px; curvature
    uniform vec4 uOptics;         // index of refraction, thickness, aberration, scatter
    uniform vec2 uWarp;           // distortion, streak
    uniform float uTime;
    uniform float uPixelRatio;

    #ifdef STRIPE
    uniform vec2 uView;           // the canvas's size, px
    uniform vec4 uBox;            // a line's centre and half length; a rim's box centre and half size
    uniform float uRadius;        // a rim's corner radius
    uniform float uSpread;        // the stripe's width, px
    uniform vec2 uStripe;         // its edge and reach on the glass, rib widths
    uniform vec2 uRim;            // where round a rim it swells (of the way), how far it reaches either side (px)
    uniform vec3 uHalves;         // a line's half below it: its width and lean; where both halves begin across

    // Where a pixel of the canvas (downwards from its top left) lies on the stripe: along it, -1 to 1 from end to end,
    // and across it, 0 at its edge to 1 at the rib's other edge. Past its ends its rib runs on, dark; round a rim, it
    // meets itself on the far side.
    void place(vec2 p, out float along, out float across) {
      vec2 q = p - uBox.xy;
      #ifdef RIM
      // In from the edge, and round it from the middle of the top: worked out for the top right quarter, then mirrored.
      vec2 a = abs(q), core = uBox.zw - uRadius, e = a - core;
      float quarter = core.x + core.y + 1.570796 * uRadius;
      float inward, around;
      if (e.x > 0. && e.y > 0.) { inward = uRadius - length(e); around = core.x + uRadius * atan(e.x, e.y); }
      else if (uBox.z - a.x < uBox.w - a.y) { inward = uBox.z - a.x; around = quarter - a.y; }
      else { inward = uBox.w - a.y; around = a.x; }
      around = q.x < 0. ? (q.y < 0. ? 4. * quarter - around : 2. * quarter + around)
                        : (q.y < 0. ? around : 2. * quarter - around);
      along = (fract(around / (4. * quarter) - uRim.x + .5) - .5) * 4. * quarter / uRim.y;
      across = max(inward, 0.) / uSpread;
      #else
      float below = step(0., q.y);
      float x = abs(q.y) / (uSpread * mix(1., uHalves.x, below));
      along = q.x / uBox.z + below * uHalves.y * x;
      across = mix(uHalves.z, 1., x);
      #endif
    }
    #endif

    float deflection(float face) {
      float x = clamp(face * uGlass.w, -.995, .995);
      float z = sqrt(1. - x*x);
      float eta = 1. / uOptics.x;
      float inward = eta*z - sqrt(1. - eta*eta*x*x);
      float lateral = inward*x;
      float exitAngle = clamp(lateral*uOptics.x, -.98, .98);
      return uOptics.y*lateral/(eta-inward*z) + .25*exitAngle/sqrt(1.-exitAngle*exitAngle);
    }

    vec2 drift(vec2 p, float t) {
      vec2 phase = 1.3*sin(6.283185 * p * vec2(.83, .71) + t*vec2(.7, -.6));
      return sin(6.283185*p.yx + phase + vec2(t, 2.-.9*t));
    }

    vec3 sampleScene(vec2 p) {
      vec2 uv = p / uSize + .5;
      vec3 c = texture2D(uScene, vec2(uv.x, 1.-uv.y)).rgb;
      return c*c;
    }

    void main() {
      vec2 pixel = floor(gl_FragCoord.xy);
      vec2 normal = uGlass.xy;
      vec2 tangent = vec2(-normal.y, normal.x);
      float width = uGlass.z;
      #ifdef STRIPE
      float along, across;
      place(vec2(gl_FragCoord.x, uView.y - gl_FragCoord.y), along, across);
      if (across >= 1.) { gl_FragColor = vec4(0.); return; }
      // The same place on the glass: on the stripe's rib, as far along it and as far in from its edge.
      vec2 p = width * (tangent * uStripe.y * along + normal * (uStripe.x - across));
      float face = 1. - 2. * across;
      #else
      vec2 p = vec2(gl_FragCoord.x, uSize.y-gl_FragCoord.y) - .5*uSize;
      float face = 2.*fract(dot(p, normal)/width)-1.;
      #endif
      float bend = deflection(face)*width;
      vec2 uv = p/uSize.y;
      vec2 warp = .65*drift(uv*.6, uTime*.17) + .35*drift(uv*1.7+5., uTime*.41);
      warp *= uWarp.x*smoothstep(0., 30., uTime);
      vec2 jitter = vec2(hash(pixel)-hash(pixel+37.), hash(pixel+71.)-hash(pixel+109.));
      vec2 center = p + width*(warp + jitter*uOptics.w*inversesqrt(1.+4.*dot(warp,warp))) + normal*bend;
      vec2 streak = tangent*width*uWarp.y;
      vec2 dispersion = normal*bend*uOptics.z;
      vec3 light = vec3(0.);
      float total = 0.;
      for (int i=0; i<9; i++) {
        float offset = (float(i)-4.)*.25;
        float weight = exp(-2.*offset*offset);
        light.r += sampleScene(center+streak*offset).r*weight;
        // Distribute the nine wavelengths across the streak without aligning the samples.
        float channel = mod(float(i)*3.+floor(float(i)/3.)*2.+3., 9.);
        vec3 split = sampleScene(center+streak*(offset*.866)+dispersion*((channel+.5)/9.));
        light.gb += split.gb * vec2(step(channel,7.)/8., 1./9.);
        total += weight;
      }
      light.r /= total;
      vec3 color = pow(clamp(light,0.,1.),vec3(1./2.2));
      float peak = max(color.r,max(color.g,color.b));
      float lum = dot(color,vec3(.2126,.7152,.0722));
      float grain = .1*smoothstep(.05,.35,peak)*(1.-.7*smoothstep(.5,1.,lum));
      vec2 grainPixel = floor(pixel/uPixelRatio);
      color *= 1.+grain*(hash(grainPixel+13.)-hash(grainPixel+61.))/max(peak,.0001);
      color = clamp(color+(hash(pixel+9.)-hash(pixel+53.))/255.,0.,1.);
      gl_FragColor = vec4(color,max(color.r,max(color.g,color.b)));
    }`;

  const motion = matchMedia('(prefers-reduced-motion: reduce)');
  let reduce = motion.matches;
  const lights = [];

  const compile = (gl, type, src) => {
    const s = gl.createShader(type);
    gl.shaderSource(s, src);
    gl.compileShader(s);
    if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) throw new Error(gl.getShaderInfoLog(s));
    return s;
  };

  const program = (gl, frag, names) => {
    const prog = gl.createProgram();
    gl.attachShader(prog, compile(gl, gl.VERTEX_SHADER, VERT));
    gl.attachShader(prog, compile(gl, gl.FRAGMENT_SHADER, frag));
    gl.bindAttribLocation(prog, 0, 'a');
    gl.linkProgram(prog);
    if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) throw new Error(gl.getProgramInfoLog(prog));
    const u = {};
    for (const name of names) u[name] = gl.getUniformLocation(prog, `u${name}`);
    return { prog, u };
  };

  const rgb = c => c.map(v => v / 255);

  const setup = light => {
    const gl = light.canvas.getContext('webgl', { antialias: false, depth: false, stencil: false, powerPreference: 'low-power' });
    if (!gl) return false;
    gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer());
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 3, -1, -1, 3]), gl.STATIC_DRAW);
    gl.enableVertexAttribArray(0);
    gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);
    light.gl = gl;
    const { preset } = light;

    const scene = program(gl, SCENE, ['Size', 'Scale', 'Turn', 'Phase', 'Ramp', 'Lamp', 'Extent']);
    gl.useProgram(scene.prog);
    gl.uniform3fv(scene.u.Lamp, [-4.5, 5, 10]);
    gl.uniform3fv(scene.u.Ramp, new Float32Array(RAMP.flatMap(rgb)));

    const kind = preset.hero ? '' : `#define STRIPE\n${preset.rim ? '#define RIM\n' : ''}`;
    const view = program(gl, kind + GLASS,
      ['Scene', 'Size', 'Time', 'Glass', 'Optics', 'Warp', 'PixelRatio', 'View', 'Box', 'Radius', 'Spread', 'Stripe',
       'Rim', 'Halves']);
    gl.useProgram(view.prog);
    gl.uniform1i(view.u.Scene, 0);
    gl.uniform4f(view.u.Optics, RIBS.ior, RIBS.thickness, RIBS.aberration, RIBS.scatter);
    gl.uniform2f(view.u.Warp, RIBS.distortion, RIBS.streak);
    gl.uniform2f(view.u.Stripe, STRIPE.edge, STRIPE.reach);
    gl.uniform3f(view.u.Halves, HALVES.below, HALVES.lean, HALVES.inset);
    const tex = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, tex);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    light.scene = scene;
    light.view = view;
    light.tex = tex;
    light.fbo = gl.createFramebuffer();
    light.sized = false;
    return true;
  };

  // How far down an element's middle is from the top of a canvas, in CSS pixels, by layout (so not moved by the
  // element's reveal animation).
  const middleOf = (el, canvas) => {
    let y = el.offsetHeight / 2;
    for (let e = el; e && e !== canvas.offsetParent; e = e.offsetParent) y += e.offsetTop;
    return y - canvas.offsetTop;
  };

  // Sizes the canvas to its box, at up to two canvas pixels per CSS pixel (drawn pixelated beyond that, so the grain
  // stays crisp), and sizes the glass: the canvas, for the hero; for a stripe, the hero's glass at the size where a rib
  // is as wide as the stripe, which is placed on the canvas.
  const resize = light => {
    const { canvas, gl, preset, scene, view } = light;
    const ratio = Math.min(devicePixelRatio, 2);
    const w = Math.max(1, Math.round(canvas.clientWidth * ratio));
    const h = Math.max(1, Math.round(canvas.clientHeight * ratio));
    if (canvas.width !== w || canvas.height !== h) { canvas.width = w; canvas.height = h; }
    gl.useProgram(view.prog);
    gl.uniform1f(view.u.PixelRatio, ratio);

    let W = w, H = h;
    if (!preset.hero) {
      // Canvas pixels per pixel of a 1440 px wide layout.
      const s = ratio * Math.min(1.25, Math.max(.5, document.documentElement.clientWidth / 1440));
      const spread = preset.spread * s;
      H = Math.round(spread * RIBS.count);
      W = Math.round(H * ASPECT);
      let box, radius = 0;
      if (preset.rim) {
        box = [w / 2, h / 2, w / 2, h / 2];
        radius = (parseFloat(getComputedStyle(canvas.parentElement).borderTopLeftRadius) || 0) * ratio;
        gl.uniform2f(view.u.Rim, preset.rim.at, preset.length * w);
      } else {
        const el = preset.line.el && document.querySelector(preset.line.el);
        const y = el ? middleOf(el, canvas) * ratio : (preset.line.at ?? .5) * h;
        box = [w / 2, y, preset.length * w, 0];
      }
      gl.uniform2f(view.u.View, w, h);
      gl.uniform4fv(view.u.Box, box);
      gl.uniform1f(view.u.Radius, radius);
      gl.uniform1f(view.u.Spread, spread);
    }
    const rad = RIBS.angle * Math.PI / 180;
    gl.uniform2f(view.u.Size, W, H);
    gl.uniform4f(view.u.Glass, Math.cos(rad), Math.sin(rad), H / RIBS.count, RIBS.curvature);

    const tw = Math.ceil(W / 4);
    const th = Math.ceil(H / 4);
    gl.bindTexture(gl.TEXTURE_2D, light.tex);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, tw, th, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
    gl.bindFramebuffer(gl.FRAMEBUFFER, light.fbo);
    gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, light.tex, 0);
    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
    // A 35° field of view across the glass's height.
    const slope = 2 * Math.tan(17.5 * Math.PI / 180) / H;
    gl.useProgram(scene.prog);
    gl.uniform2f(scene.u.Size, tw, th);
    gl.uniform2f(scene.u.Scale, slope * W / tw, slope * H / th);
    light.w = w;
    light.h = h;
    light.tw = tw;
    light.th = th;
    light.sized = true;
  };

  // From the world to the block's space, for a block turned by yaw (about y) then pitch (about x): the transpose of its
  // rotation, which is that rotation's rows laid out as columns.
  const turn = (yaw, pitch) => {
    const cy = Math.cos(yaw), sy = Math.sin(yaw), cx = Math.cos(pitch), sx = Math.sin(pitch);
    return new Float32Array([cy, sy * sx, sy * cx, 0, cx, -sx, -sy, cy * sx, cy * cx]);
  };

  // The pointer, -1 to 1 across the window.
  const pointer = { x: 0, y: 0 };
  addEventListener('pointermove', e => {
    if (reduce) return;
    pointer.x = e.clientX / innerWidth * 2 - 1;
    pointer.y = e.clientY / innerHeight * 2 - 1;
  }, { passive: true });

  const draw = light => {
    const { gl, preset, scene, view } = light;
    if (!gl || gl.isContextLost()) return;
    if (!light.sized) resize(light);
    // A light's own clock runs while it is on screen. Reduced motion shows it grown, at the start of its movement.
    const elapsed = reduce ? 0 : light.elapsed;
    // Critically damped spring, starting at rest.
    const growth = reduce ? 1 : 1 - (1 + 2 * elapsed) * Math.exp(-2 * elapsed);
    gl.bindFramebuffer(gl.FRAMEBUFFER, light.fbo);
    gl.viewport(0, 0, light.tw, light.th);
    gl.useProgram(scene.prog);
    gl.uniform1f(scene.u.Phase, (10000 + .1 * elapsed) % (4 * Math.PI));
    gl.uniform1f(scene.u.Extent, Math.max(.001, 3.5 * growth));
    gl.uniformMatrix3fv(scene.u.Turn, false, turn(light.yaw, light.pitch));
    gl.drawArrays(gl.TRIANGLES, 0, 3);
    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
    gl.viewport(0, 0, light.w, light.h);
    gl.useProgram(view.prog);
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, light.tex);
    gl.uniform1f(view.u.Time, elapsed);
    gl.drawArrays(gl.TRIANGLES, 0, 3);
    if (preset.hero && !light.canvas.hasAttribute('data-ready')) light.canvas.dataset.ready = '';
  };

  document.querySelectorAll('canvas.light[data-light]').forEach(canvas => {
    const preset = PRESETS[canvas.dataset.light];
    if (!preset) return;
    const light = { canvas, preset, visible: false, elapsed: 0, yaw: 0, pitch: 0, yawSpeed: 0, pitchSpeed: 0 };
    try { if (!setup(light)) return; } catch (e) { console.warn('light:', e); return; }
    canvas.addEventListener('webglcontextlost', e => { e.preventDefault(); light.gl = null; });
    canvas.addEventListener('webglcontextrestored', () => { try { setup(light); draw(light); } catch (_) {} });
    lights.push(light);
  });
  if (!lights.length) return;

  const replace = light => {
    if (!light.gl) return;
    light.sized = false;
    if (reduce || !light.visible) draw(light);
  };
  // A line placed by an element follows it, so lights are placed again once the fonts have set the text.
  document.fonts?.ready.then(() => lights.forEach(replace));

  const ro = new ResizeObserver(entries => {
    for (const e of entries) {
      const light = lights.find(l => l.canvas === e.target);
      if (light) replace(light);
    }
  });
  const io = new IntersectionObserver(entries => {
    for (const e of entries) {
      const light = lights.find(l => l.canvas === e.target);
      if (!light) continue;
      light.visible = e.isIntersecting;
      if (light.visible) draw(light);
    }
    if (!reduce) wake();
  }, { rootMargin: '120px 0px' });
  lights.forEach(l => { ro.observe(l.canvas); io.observe(l.canvas); });

  motion.addEventListener('change', () => {
    reduce = motion.matches;
    lights.forEach(light => {
      light.yaw = light.pitch = light.yawSpeed = light.pitchSpeed = 0;
      if (!reduce) light.elapsed = 0;
      if (light.visible) draw(light);
    });
    if (!reduce) wake();
  });

  // One loop for every light on screen, at about 30 frames a second. Each block turns toward the pointer on a spring.
  let raf = 0;
  let last = 0;
  const frame = ms => {
    raf = 0;
    const on = lights.filter(l => l.visible && l.gl);
    if (reduce || !on.length) return;
    if (ms - last >= 32) {
      const dt = Math.min((ms - last) / 1000, .1);
      last = ms;
      const decay = Math.exp(-10 * dt);
      for (const light of on) {
        light.elapsed += dt;
        for (const [angle, speed, target] of [
          ['pitch', 'pitchSpeed', .3 * pointer.x], ['yaw', 'yawSpeed', .3 * pointer.y],
        ]) {
          const delta = light[angle] - target;
          const velocity = light[speed] + 10 * delta;
          light[angle] = target + (delta + velocity * dt) * decay;
          light[speed] = (light[speed] - 10 * velocity * dt) * decay;
        }
        draw(light);
      }
    }
    raf = requestAnimationFrame(frame);
  };
  function wake() { if (!raf) raf = requestAnimationFrame(frame); }
})();

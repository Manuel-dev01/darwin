"use client";
import { useEffect, useRef } from "react";
import type * as THREE from "three";

/** One tower per curator sleeve. Index 4 is the probation sleeve (dashed wireframe on a dust slab). */
export const TOWERS = ["VolBand", "Mean Revert", "Passive Benchmark", "Momentum Skew", "Signed Range Agent"] as const;

export type LiveTower = { label: string; height: number; x: number; hidden?: boolean; probation?: boolean };

type Scene = {
  x: number[];
  z: number[];
  h: number[];
  pv: number; // probation sleeve visibility
  grid: number;
  tape: number;
  bench: number; // holding planes
  flow: number; // claim cubes moving between sleeves
  cam: [number, number, number]; // azimuth, elevation, radius
};

const X = [-3, -1.5, 0, 1.5, 3];
const Z0 = [0, 0, 0, 0, 0];
const H0 = [2.5, 2.5, 2.5, 2.5, 2.5];
const W = [5.2, 3.6, 4.2, 1.3, 2.5];

/** Chapters 0..6. The last one is replaced by live weights when they are available. */
const SCENES: Scene[] = [
  { x: X, z: Z0, h: H0, pv: 0, grid: 1, tape: 0, bench: 0, flow: 0, cam: [0.75, 0.42, 18] },
  { x: [-5.2, -1.2, 2.6, 5.4, 3], z: [-3.6, 3, -1.8, 2.6, 0], h: [3.5, 1.1, 2.1, 2.9, 2.5], pv: 0, grid: 0.1, tape: 0, bench: 0, flow: 0, cam: [0.95, 0.6, 23] },
  { x: X, z: Z0, h: H0, pv: 0, grid: 1, tape: 1, bench: 0, flow: 0, cam: [0.45, 0.28, 18] },
  { x: X, z: Z0, h: [3.3, 2.9, 2.6, 1.7, 2.5], pv: 0, grid: 1, tape: 0.5, bench: 1, flow: 0, cam: [0.55, 0.22, 16] },
  { x: X, z: Z0, h: W, pv: 0, grid: 1, tape: 0.3, bench: 0, flow: 1, cam: [0.8, 0.36, 19] },
  { x: X, z: Z0, h: W, pv: 1, grid: 1, tape: 0.3, bench: 0, flow: 0, cam: [-0.35, 0.3, 17] },
  { x: X, z: Z0, h: W, pv: 1, grid: 0.4, tape: 0, bench: 0, flow: 0, cam: [0, 0.06, 20] },
];
export const CHAPTERS = SCENES.length;

const mix = (a: number, b: number, f: number) => a + (b - a) * f;
const smooth = (t: number) => t * t * (3 - 2 * t);

/**
 * Sticky WebGL stage behind the landing chapters. Scroll progress through `wrap` (one viewport per chapter) picks
 * the scene; `live` (one entry per tower, or null) drives the final, front-on "leaderboard" chapter.
 */
export function TowerStage({
  wrap,
  live,
  onChapter,
}: {
  wrap: React.RefObject<HTMLDivElement | null>;
  live: (LiveTower | null)[] | null;
  onChapter: (ch: number) => void;
}) {
  const stage = useRef<HTMLDivElement>(null);
  const liveRef = useRef(live);
  liveRef.current = live;
  const chRef = useRef(onChapter);
  chRef.current = onChapter;

  useEffect(() => {
    const el = stage.current;
    if (!el) return;
    let disposed = false;
    let cleanup = () => {};

    import("three")
      .then((T) => {
        if (disposed) return;
        cleanup = mount(T, el, wrap, liveRef, chRef);
      })
      .catch(() => {
        // no WebGL or the chunk failed: the chapters still read without the stage
      });
    return () => {
      disposed = true;
      cleanup();
    };
  }, [wrap]);

  return <div ref={stage} className="stage" aria-hidden="true" />;
}

function mount(
  T: typeof THREE,
  el: HTMLDivElement,
  wrap: React.RefObject<HTMLDivElement | null>,
  liveRef: React.RefObject<(LiveTower | null)[] | null>,
  chRef: React.RefObject<(ch: number) => void>,
): () => void {
  let r: THREE.WebGLRenderer;
  try {
    r = new T.WebGLRenderer({ antialias: true, alpha: true });
  } catch {
    return () => {};
  }
  const reduced = matchMedia("(prefers-reduced-motion: reduce)").matches;
  r.setPixelRatio(Math.min(2, devicePixelRatio));
  r.domElement.style.cssText = "position:absolute;inset:0;width:100%;height:100%";
  el.appendChild(r.domElement);

  const scene = new T.Scene();
  const cam = new T.PerspectiveCamera(30, 1, 0.1, 200);
  scene.add(new T.HemisphereLight(0xffffff, 0x777777, 1.7));
  const sun = new T.DirectionalLight(0xffffff, 1.3);
  sun.position.set(6, 12, 8);
  scene.add(sun);

  const grid = new T.GridHelper(16, 16);
  (grid.material as THREE.Material).transparent = true;
  scene.add(grid);

  const box = new T.BoxGeometry(1.1, 1, 1.1);
  const edges = new T.EdgesGeometry(box);
  const towers = TOWERS.map((name, i) => {
    const g = new T.Group();
    const mesh = new T.Mesh(box, new T.MeshLambertMaterial({ transparent: true }));
    const edge =
      i === 4
        ? new T.LineSegments(edges, new T.LineDashedMaterial({ dashSize: 0.12, gapSize: 0.08, transparent: true }))
        : new T.LineSegments(edges, new T.LineBasicMaterial({ transparent: true }));
    if (i === 4) edge.computeLineDistances();
    g.add(mesh, edge);
    scene.add(g);
    const lab = document.createElement("div");
    lab.className = "stage-label";
    lab.textContent = name;
    el.appendChild(lab);
    return { g, mesh, edge, lab, text: name as string, w: 0, sx: 0, sy: 0 };
  });
  const dust = new T.Mesh(new T.BoxGeometry(1.1, 0.14, 1.1), new T.MeshLambertMaterial({ transparent: true }));
  scene.add(dust);
  const planeG = new T.PlaneGeometry(1.9, 1.9);
  const planes = [0, 1, 2, 3].map(() => {
    const m = new T.Mesh(planeG, new T.MeshBasicMaterial({ transparent: true, side: T.DoubleSide, depthWrite: false }));
    m.rotation.x = -Math.PI / 2;
    scene.add(m);
    return m;
  });
  const NP = 160;
  const tapeG = new T.BufferGeometry();
  tapeG.setAttribute("position", new T.BufferAttribute(new Float32Array(NP * 3), 3));
  const tape = new T.Line(tapeG, new T.LineBasicMaterial({ transparent: true }));
  scene.add(tape);
  const flowG = new T.BoxGeometry(0.17, 0.17, 0.17);
  const flow = Array.from({ length: 26 }, () => {
    const m = new T.Mesh(flowG, new T.MeshLambertMaterial({ transparent: true }));
    scene.add(m);
    return m;
  });

  const recolor = () => {
    const cs = getComputedStyle(document.documentElement);
    const C = (v: string, fb: string) => new T.Color(cs.getPropertyValue(v).trim() || fb);
    const ink = C("--color-text", "#201e1d");
    const red = C("--color-accent", "#ec3013");
    // the scene keeps the light greys in both themes (as in the design): light gridlines on dark, and the
    // dark / light grey towers stay distinguishable from ink
    const n7 = new T.Color("#605d5d");
    const n4 = new T.Color("#bab6b6");
    const n3 = new T.Color("#d6d1d0");
    [ink, n7, n4, red, ink].forEach((c, i) => {
      towers[i].mesh.material.color = c;
      (towers[i].edge.material as THREE.LineBasicMaterial).color = i === 0 ? n4 : ink;
    });
    (dust.material as THREE.MeshLambertMaterial).color = ink;
    (grid.material as THREE.LineBasicMaterial).color = n3;
    planes.forEach((p) => (p.material.color = red));
    tape.material.color = red;
    flow.forEach((f) => (f.material.color = ink));
  };
  recolor();
  const themeObs = new MutationObserver(() => requestAnimationFrame(recolor));
  themeObs.observe(document.documentElement, { attributes: true, attributeFilter: ["data-theme"] });
  const mq = matchMedia("(prefers-color-scheme: dark)");
  const onMq = () => requestAnimationFrame(recolor);
  mq.addEventListener("change", onMq);

  const mouse = { x: 0, y: 0 };
  const onMove = (e: MouseEvent) => {
    mouse.x = (e.clientX / innerWidth) * 2 - 1;
    mouse.y = (e.clientY / innerHeight) * 2 - 1;
  };
  if (!reduced) addEventListener("mousemove", onMove);

  const size = () => {
    const w = el.clientWidth;
    const h = el.clientHeight;
    r.setSize(w, h, false);
    cam.aspect = w / h;
    // on wide screens the towers sit right of the copy column
    // on narrow screens they pull back and drop into the lower part of the screen, below the copy
    if (w > 900) cam.setViewOffset(w, h, -w * 0.2, 0, w, h);
    else if (w < 700) cam.setViewOffset(w, h, 0, -h * 0.19, w, h);
    else cam.clearViewOffset();
    pull = Math.min(1.9, Math.max(1, 0.85 / cam.aspect));
    cam.updateProjectionMatrix();
  };
  let pull = 1;
  const ro = new ResizeObserver(size);
  ro.observe(el);
  size();

  // render only while the stage is on screen
  let visible = true;
  const io = new IntersectionObserver(([e]) => (visible = e.isIntersecting));
  if (wrap.current) io.observe(wrap.current);

  const sceneAt = (i: number): Scene => {
    const lv = liveRef.current;
    if (i !== SCENES.length - 1 || !lv) return SCENES[i];
    const s = SCENES[i];
    return {
      ...s,
      x: s.x.map((x, j) => lv[j]?.x ?? x),
      h: s.h.map((h, j) => lv[j]?.height ?? h),
      pv: lv[4] && !lv[4].hidden ? 1 : 0,
    };
  };

  const cur = structuredClone(SCENES[0]);
  const cm = { x: 0, y: 0 };
  const v = new T.Vector3();
  const clock = new T.Clock();
  let lastCh = -1;
  let raf = 0;

  const loop = () => {
    raf = requestAnimationFrame(loop);
    const wr = wrap.current;
    let p = 0;
    if (wr) {
      const secs = wr.querySelectorAll<HTMLElement>("section.chapter");
      for (let k = 0; k < secs.length; k++) {
        const r = secs[k].getBoundingClientRect();
        if (r.top <= 0) p = k + Math.min(1, -r.top / Math.max(1, r.height));
      }
      p = Math.max(0, Math.min(SCENES.length - 1, p));
    }
    const ch = Math.round(p);
    if (ch !== lastCh) {
      lastCh = ch;
      chRef.current?.(ch);
    }
    if (!visible) return;
    const t = reduced ? 0 : clock.getElapsedTime();
    const i = Math.min(SCENES.length - 2, Math.floor(p));
    const f = smooth(Math.min(1, p - i));
    const A = sceneAt(i);
    const B = sceneAt(i + 1);
    const k = reduced ? 1 : 0.09;
    for (let j = 0; j < 5; j++) {
      cur.x[j] = mix(cur.x[j], mix(A.x[j], B.x[j], f), k);
      cur.z[j] = mix(cur.z[j], mix(A.z[j], B.z[j], f), k);
      cur.h[j] = mix(cur.h[j], mix(A.h[j], B.h[j], f), k);
    }
    for (const q of ["pv", "grid", "tape", "bench", "flow"] as const) cur[q] = mix(cur[q], mix(A[q], B[q], f), k);
    for (let j = 0; j < 3; j++) cur.cam[j] = mix(cur.cam[j], mix(A.cam[j], B.cam[j], f), k);
    cm.x = mix(cm.x, mouse.x, 0.05);
    cm.y = mix(cm.y, mouse.y, 0.05);

    const lv = liveRef.current;
    const proof = p > SCENES.length - 1.5;
    towers.forEach((o, j) => {
      const h = cur.h[j] + (j < 4 ? Math.sin(t * 1.3 + j) * 0.03 : 0);
      o.g.position.set(cur.x[j], h / 2, cur.z[j]);
      o.g.scale.y = Math.max(0.01, h);
      // once the agent has been promoted it is a live sleeve like the others: solid, no dust slab
      const liveAgent = proof && !!lv?.[4] && !lv[4]!.hidden && !lv[4]!.probation;
      const gone = proof && lv?.[j]?.hidden;
      const op = gone ? 0 : j === 4 ? cur.pv : 1;
      o.mesh.material.opacity = j === 4 ? (liveAgent ? op : 0.06 * op) : 1;
      if (j === 4) {
        const dm = o.edge.material as THREE.LineDashedMaterial;
        dm.dashSize = liveAgent ? 100 : 0.12;
        dm.gapSize = liveAgent ? 0 : 0.08;
      }
      (o.edge.material as THREE.LineBasicMaterial).opacity = op;
      o.g.visible = op > 0.01;
      const text = proof && lv?.[j] && !lv[j]!.hidden ? lv[j]!.label : TOWERS[j];
      if (text !== o.text || !o.w) {
        o.lab.textContent = o.text = text;
        o.w = o.lab.offsetWidth;
      }
      v.set(cur.x[j], h + 0.35, cur.z[j]).project(cam);
      o.sx = ((v.x + 1) / 2) * el.clientWidth;
      o.sy = ((1 - v.y) / 2) * el.clientHeight;
      o.lab.style.opacity = String(op * (Math.abs(p - 1) < 0.5 ? 0.4 : 1));
    });
    // lift a label that would overlap one already placed (equal weights give equal heights)
    const placed: typeof towers = [];
    [...towers].sort((a, b) => a.sx - b.sx).forEach((o) => {
      for (const q of placed) {
        if (Math.abs(o.sx - q.sx) < (o.w + q.w) / 2 + 4 && Math.abs(o.sy - q.sy) < 24) o.sy = q.sy - 24;
      }
      placed.push(o);
      o.lab.style.transform = `translate(${o.sx.toFixed(1)}px,${o.sy.toFixed(1)}px) translate(-50%,-100%)`;
    });
    dust.position.set(cur.x[4], 0.07, cur.z[4]);
    const agentLive = proof && !!lv?.[4] && !lv[4]!.hidden && !lv[4]!.probation;
    dust.material.opacity = agentLive ? 0 : cur.pv;
    dust.visible = !agentLive && cur.pv > 0.01;
    planes.forEach((m, j) => {
      m.position.set(cur.x[j], 2.5, cur.z[j]);
      m.material.opacity = 0.28 * cur.bench;
      m.visible = cur.bench > 0.01;
    });
    (grid.material as THREE.Material).opacity = 0.9 * cur.grid;
    const pos = tapeG.attributes.position.array as Float32Array;
    for (let n = 0; n < NP; n++) {
      const x = -5.5 + (n / (NP - 1)) * 11;
      const s = x * 0.9 + t * 0.8;
      pos[n * 3] = x;
      pos[n * 3 + 1] = 6.4 + Math.sin(s) * 0.35 + Math.sin(s * 2.7) * 0.15;
      pos[n * 3 + 2] = -1.6;
    }
    tapeG.attributes.position.needsUpdate = true;
    tape.material.opacity = cur.tape;
    tape.visible = cur.tape > 0.01;
    flow.forEach((m, n) => {
      // claims leave the losing sleeve (Momentum Skew) for the two that are winning
      const s = (t * 0.35 + n / flow.length + (reduced ? n * 0.37 : 0)) % 1;
      const src = 3;
      const dst = n % 3 === 0 ? 1 : 0;
      m.position.set(
        mix(cur.x[src], cur.x[dst], s),
        mix(cur.h[src], cur.h[dst], s) + 0.2 + Math.sin(s * Math.PI) * 2.2,
        mix(cur.z[src], cur.z[dst], s) + Math.sin(n * 2.1) * 0.3,
      );
      m.rotation.set(t + n, t * 0.7, 0);
      m.material.opacity = cur.flow * Math.sin(s * Math.PI);
      m.visible = cur.flow > 0.02;
    });
    const th = cur.cam[0] + cm.x * 0.22;
    const ph = Math.max(0.02, cur.cam[1] - cm.y * 0.08);
    const R = cur.cam[2] * pull;
    cam.position.set(R * Math.sin(th) * Math.cos(ph), R * Math.sin(ph) + 2, R * Math.cos(th) * Math.cos(ph));
    cam.lookAt(0, 2, 0);
    r.render(scene, cam);
  };
  loop();

  return () => {
    cancelAnimationFrame(raf);
    removeEventListener("mousemove", onMove);
    mq.removeEventListener("change", onMq);
    themeObs.disconnect();
    ro.disconnect();
    io.disconnect();
    towers.forEach((o) => o.lab.remove());
    scene.traverse((o) => {
      const m = o as THREE.Mesh;
      m.geometry?.dispose();
      const mat = m.material as THREE.Material | THREE.Material[] | undefined;
      if (Array.isArray(mat)) mat.forEach((x) => x.dispose());
      else mat?.dispose();
    });
    r.dispose();
    r.domElement.remove();
  };
}

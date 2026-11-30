// Compacts ../out/replay_bleeder.json (written by the replay with RECORD=true) into src/data/replay.json.
//   REPLAY=true RECORD=true NOISE_BPS=1000 CSV=test/sim/data/ethusd_5m_holdout.csv FOUNDRY_PROFILE=sim \
//     forge test --match-path test/sim/Replay.t.sol --match-test test_bleederIsStarved -vv
import { readFileSync, writeFileSync, mkdirSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..", "..");
const raw = JSON.parse(readFileSync(join(root, "out", "replay_bleeder.json"), "utf8"));
const keys = ["passive", "volBand", "momentum", "meanRevert", "bleeder"];
const num = (x) => Number(BigInt(x));
const bps = (x) => Math.round(num(x) / 1e14 * 10) / 10; // WAD -> bps, one decimal

const data = {
  source: "test/sim/Replay.t.sol test_bleederIsStarved, RECORD=true",
  csv: raw.csv,
  noiseBps: num(raw.noiseBps),
  eta: num(raw.etaWad) / 1e18,
  rhoBps: num(raw.rhoBps),
  floorBps: num(raw.floorBps),
  epochs: raw.t.length,
  t: raw.t.map(num),
  price: raw.priceE8.map((p) => Math.round(num(p) / 1e6) / 100),
  vsHodlBps: raw.darwin.map((d, i) => Math.round((num(d) - num(raw.hodl[i])) / 1e14)),
  weightBps: keys.map((k) => raw[`w_${k}`].map(bps)),
  alphaBps: keys.map((k) => raw[`a_${k}`].map(bps)),
};
const dest = join(root, "frontend", "src", "data", "replay.json");
mkdirSync(dirname(dest), { recursive: true });
writeFileSync(dest, JSON.stringify(data));
const last = data.epochs - 1;
console.log(`wrote ${dest}: ${data.epochs} epochs; final weights bps`, data.weightBps.map((w) => w[last]), "alpha bps", data.alphaBps.map((a) => a[last]));

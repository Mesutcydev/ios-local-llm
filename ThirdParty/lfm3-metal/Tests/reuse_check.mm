// Checks the prompt reuse in ../Engine/lfm.mm on a Mac: reused rows must equal freshly read ones, the drafter's
// included. It compares values, not text, so it also works on an M4. Not part of the app. TARGET.bin and DRAFT.bin are
// the engine's files (App/lfm_convert or Liquid AI's lfm.py). From this folder, about 40 s:
//   cp ../Engine/lfm.metal /tmp/ && clang++ -O2 -std=c++17 -fobjc-arc -I../Engine reuse_check.mm -framework Metal \
//     -framework Foundation -framework QuartzCore -o /tmp/reuse_check && /tmp/reuse_check TARGET.bin DRAFT.bin
#define LFM_LIB 1
#include "lfm.mm"
static int bad = 0;
static void ok(const char* w, bool p) { printf("%s %s\n", p ? "PASS" : "FAIL", w); bad += !p; }
static int stop_after = -1;
static lfm_stats go(lfm_engine* e, const std::vector<int>& p, int n, std::vector<int>* out = nullptr) {
  lfm_stats s; char err[512] = "";
  if (lfm_generate(e, p.data(), int(p.size()), nullptr, 0, n, -1, 15, 0.2f, 50, 7, 1.05f, 0,
      [](int t, void* u) { if (u) ((std::vector<int>*)u)->push_back(t); }, [](void*) { return stop_after >= 0 && stop_after-- == 0 ? 1 : 0; }, out, &s, err, sizeof err)) { printf("ERR %s\n", err); exit(1); }
  return s;
}
static bool rows_equal(id<MTLBuffer> a, id<MTLBuffer> b, int heads, int L, int D, int P) {
  const char *x = (const char*)a.contents, *y = (const char*)b.contents; const size_t rb = size_t(D) * 2;
  for (int h = 0; h < heads; ++h) if (memcmp(x + h * L * rb, y + h * L * rb, P * rb)) return false;
  return true;
}
static void same(const char* w, lfm_engine* a, lfm_engine* b, int P) {
  Engine &x = a->eng, &y = b->eng;
  bool kv = rows_equal(x.kvK, y.kvK, x.nattn * x.m.Hkv, x.Lmax, x.m.D, P) && rows_equal(x.kvV, y.kvV, x.nattn * x.m.Hkv, x.Lmax, x.m.D, P);
  bool dr = rows_equal(x.dK, y.dK, x.dm.L * x.dm.Hkv, x.Lmax, x.dm.D, P) && rows_equal(x.dV, y.dV, x.dm.L * x.dm.Hkv, x.Lmax, x.dm.D, P);
  const char* q = (const char*)x.dK.contents; bool any = false; for (int i = 0; i < 4096; ++i) any |= q[i] != 0;
  ok((std::string(w) + ": model rows").c_str(), kv); ok((std::string(w) + ": drafter rows").c_str(), dr && any);
  ok((std::string(w) + ": kept conv states").c_str(), x.saved.back() == y.saved.back() && !memcmp((char*)x.csave.contents + (x.saved.size() - 1) * x.cstate.length, (char*)y.csave.contents + (y.saved.size() - 1) * y.cstate.length, x.cstate.length));
}
int main(int, char** v) {
  char err[512] = ""; auto open = [&] { auto* e = lfm_open(v[1], v[2], 8192, 8192, 15, err, sizeof err); if (!e) { printf("%s\n", err); exit(1); } return e; };
  srand(3); auto rnd = [](int n) { std::vector<int> r; for (int i = 0; i < n; ++i) r.push_back(1000 + rand() % 40000); return r; };
  auto cat = [](std::vector<int> a, const std::vector<int>& b) { a.insert(a.end(), b.begin(), b.end()); return a; };
  const auto sys = rnd(2500), hint = rnd(300), q1 = rnd(60), q2 = rnd(700);
  const auto A = cat(cat(sys, hint), q1), B = cat(sys, q2);
  auto *u = open(), *f = open(); std::vector<int> tu, tf;
  go(u, A, 20); auto s = go(u, B, 40, &tu); auto sf = go(f, B, 40, &tf);
  printf("  changed after 2500 of %zu tokens: reused %d, read in %.0f ms instead of %.0f\n", B.size(), s.reused, s.prefill_ms, sf.prefill_ms);
  ok("a change after the system prompt keeps the chunks before it", s.reused == 2048 && sf.reused == 0);
  ok("same tokens as a fresh engine", tu == tf); same("after the change", u, f, int(B.size()));
  auto w = open(), g = open(); s = go(w, sys, 1); ok("a one-token run reads the prefix", s.tokens == 1 && w->eng.saved.back() == 2468);
  tu.clear(), tf.clear(); s = go(w, A, 40, &tu); go(g, sys, 1), go(g, rnd(50), 1); ok("an unrelated prompt keeps nothing", g->eng.saved.size() == 1);
  ok("the prefix is reused up to its tail", s.reused == 2468); s = go(w, B, 1); ok("and again when what follows changes", s.reused == 2468);
  auto z = open(); stop_after = 2; s = go(z, B, 40); stop_after = -1; ok("a run stopped while reading keeps its chunks", s.tokens == 0 && z->eng.saved.back() == 2048);
  tu.clear(); s = go(z, B, 40, &tu); tf.clear(); lfm_close(f); f = open(); go(f, B, 40, &tf); ok("and the next run continues from them, same tokens", s.reused == 2048 && tu == tf); same("after a stop", z, f, int(B.size()));
  auto P = rnd(100); bool good = true; for (int i = 0; i < 30; ++i) { P = cat(P, rnd(40)); s = go(z, P, 1); good &= i == 0 || s.reused == int(P.size()) - 40 - 32; }
  ok("30 turns: every one reads only its new part, at most 20 states kept", good && z->eng.saved.size() == Engine::SAVES);
  printf("  states: %.1f MB\n", z->eng.csave.length / 1e6); printf(bad ? "%d FAILED\n" : "ALL PASS\n", bad); return bad != 0;
}

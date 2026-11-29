// See ahc.h.
#include "ahc.h"

#include <algorithm>
#include <cmath>
#include <numeric>

namespace lsd {

namespace {

struct Merge {
  int a, b;  // representative observations of the two merged clusters
  double height;
};

// Condensed upper-triangle index of (i, j), i < j.
inline size_t cidx(size_t n, size_t i, size_t j) { return i * (2 * n - i - 1) / 2 + (j - i - 1); }

struct Dsu {
  std::vector<int> p;
  explicit Dsu(int n) : p(n) { std::iota(p.begin(), p.end(), 0); }
  int find(int x) {
    while (p[x] != x) x = p[x] = p[p[x]];
    return x;
  }
  void unite(int a, int b) { p[find(a)] = find(b); }
};

}  // namespace

std::vector<int> cluster_complete_linkage(const float *emb, int n, int d,
                                          int num_clusters, double threshold) {
  if (n <= 0) return {};
  if (n == 1) return {0};

  // normalise rows (float, like sherpa's Eigen rowwise().normalize())
  std::vector<float> m(emb, emb + (size_t)n * d);
  for (int i = 0; i < n; ++i) {
    float *r = &m[(size_t)i * d];
    float s = 0.f;
    for (int k = 0; k < d; ++k) s += r[k] * r[k];
    s = std::sqrt(s);
    if (s > 0.f) {
      for (int k = 0; k < d; ++k) r[k] /= s;
    }
  }
  std::vector<double> dist((size_t)n * (n - 1) / 2);
  for (int i = 0; i < n; ++i) {
    const float *a = &m[(size_t)i * d];
    for (int j = i + 1; j < n; ++j) {
      const float *b = &m[(size_t)j * d];
      float dot = 0.f;
      for (int k = 0; k < d; ++k) dot += a[k] * b[k];
      const double dis = 1.0 - (double)dot;
      dist[cidx(n, i, j)] = dis < 0 ? 0 : dis;
    }
  }
  auto D = [&](int i, int j) -> double & { return dist[i < j ? cidx(n, i, j) : cidx(n, j, i)]; };

  // nearest-neighbour chain, complete linkage (Lance-Williams: max)
  std::vector<Merge> merges;
  merges.reserve(n - 1);
  std::vector<char> active(n, 1);
  std::vector<int> chain;
  chain.reserve(n);
  int first_active = 0;
  for (int step = 0; step < n - 1; ++step) {
    if (chain.empty()) {
      while (!active[first_active]) ++first_active;
      chain.push_back(first_active);
    }
    int a, b;
    while (true) {
      a = chain.back();
      const int prev = chain.size() > 1 ? chain[chain.size() - 2] : -1;
      b = prev;
      double best = prev >= 0 ? D(a, prev) : INFINITY;
      for (int j = 0; j < n; ++j) {
        if (!active[j] || j == a) continue;
        const double v = D(a, j);
        if (v < best) {
          best = v;
          b = j;
        }
      }
      if (b == prev) break;  // reciprocal nearest neighbours
      chain.push_back(b);
    }
    chain.pop_back();
    chain.pop_back();
    const double h = D(a, b);
    merges.push_back({a, b, h});
    // keep the merged cluster in slot b
    active[a] = 0;
    for (int k = 0; k < n; ++k) {
      if (!active[k] || k == b) continue;
      double &dk = D(k, b);
      dk = std::max(dk, D(k, a));
    }
  }

  std::stable_sort(merges.begin(), merges.end(),
                   [](const Merge &x, const Merge &y) { return x.height < y.height; });

  // number of merges to perform
  int k;
  if (num_clusters > 0) {
    k = n - num_clusters;
    // fastcluster's cutree_k puts everything in cluster 0 when nclust > n or < 2
    if (num_clusters > n || num_clusters < 2) k = n - 1;
  } else {
    k = 0;
    while (k < n - 1 && merges[k].height < threshold) ++k;
  }
  k = std::max(0, std::min(k, n - 1));

  Dsu dsu(n);
  for (int i = 0; i < k; ++i) dsu.unite(merges[i].a, merges[i].b);
  std::vector<int> label_of_root(n, -1), labels(n);
  int next = 0;
  for (int j = 0; j < n; ++j) {
    const int r = dsu.find(j);
    if (label_of_root[r] < 0) label_of_root[r] = next++;
    labels[j] = label_of_root[r];
  }
  return labels;
}

}  // namespace lsd

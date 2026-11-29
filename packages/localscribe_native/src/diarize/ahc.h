// Agglomerative clustering of speaker embeddings, the way sherpa-onnx's
// FastClustering does it (fastcluster, complete linkage on cosine
// dissimilarity), so that cluster labels match what LocalScribe produced with
// sherpa-onnx. The dendrogram is built with the nearest-neighbour-chain
// algorithm (valid for complete linkage), then cut like fastcluster's
// cutree_k / cutree_cdist.
//
// sherpa-onnx is Apache-2.0, Copyright (c) 2024 Xiaomi Corporation;
// fastcluster is BSD-2, Copyright (c) Daniel Muellner.
#pragma once
#include <vector>

namespace lsd {

// emb: n rows of d floats (row-major; copied, rows are length-normalised).
// If num_clusters > 0 the tree is cut into that many clusters, otherwise at
// cosine dissimilarity `threshold` (merges with height < threshold are made).
// Labels are 0-based and numbered by first appearance. Returns n labels.
std::vector<int> cluster_complete_linkage(const float *emb, int n, int d,
                                          int num_clusters, double threshold);

}  // namespace lsd

// Offline topology experiment. No Devices, media or networking are started.
#include <algorithm>
#include <iomanip>
#include <iostream>
#include <numeric>
#include <random>
#include <stdexcept>
#include <vector>

using namespace std;
using Graph = vector<vector<int>>;
constexpr int devices = 10000;

void linkPeers(Graph& g, int a, int b) {
    if (a == b || find(g[a].begin(), g[a].end(), b) != g[a].end())
        throw logic_error("self link or duplicate");
    g[a].push_back(b);
    g[b].push_back(a);
}

// Controlled comparison: add one random perfect matching per degree.
// Reuse each seed so the degree-nine graph extends the degree-eight graph.
Graph fixedDegree(int target, mt19937 rng) {
    Graph g(devices);
    vector<int> order(devices);
    iota(order.begin(), order.end(), 0);
    for (int d = 0; d < target; ++d) {
        for (;;) {
            shuffle(order.begin(), order.end(), rng);
            int i = 0;
            for (; i < devices; i += 2) {
                auto& peers = g[order[i]];
                if (find(peers.begin(), peers.end(), order[i+1]) != peers.end()) break;
            }
            if (i == devices) break;
        }
        for (int i = 0; i < devices; i += 2) linkPeers(g, order[i], order[i+1]);
    }
    return g;
}

// Idealised sequential joins. Try random Reception contacts one at a time.
// The contact introduces two neighbours per hop for three hops. Assume
// nearer callbacks win, all paths work, and underfilled searches retry.
// Target nine also assumes the runtime's eight-candidate cap is raised.
Graph joining(int target, mt19937 rng) {
    Graph g(devices);
    vector<int> seen(devices, -1);
    for (int id = 1; id < devices; ++id) {
        int needed = min(id, target);
        while (needed > 0) {
            int root = uniform_int_distribution<int>(0, id-1)(rng);
            if (seen[root] == id) continue;
            seen[root] = id;
            struct Visit { int peer, parent, depth; };
            vector<Visit> queue{{root, -1, 0}};
            for (size_t i = 0; i < queue.size() && needed; ++i) {
                auto [peer, parent, depth] = queue[i];
                auto next = g[peer];
                if (int(next.size()) < 3*target) {
                    linkPeers(g, id, peer);
                    --needed;
                }
                if (!needed || depth == 3) continue;
                next.erase(remove(next.begin(), next.end(), parent), next.end());
                shuffle(next.begin(), next.end(), rng);
                next.resize(min<size_t>(2, next.size()));
                for (int other : next) {
                    if (seen[other] == id) continue;
                    seen[other] = id;
                    queue.push_back({other, peer, depth+1});
                }
            }
        }
    }
    return g;
}

// Unit-cost links. Each possible broadcaster is the root once.
void measure(const Graph& g, const char* model, int target, int seed) {
    vector<int> hops(devices), queue(devices), furthest(devices);
    long long total = 0, degree = 0;
    int maxDegree = 0;
    for (int root = 0; root < devices; ++root) {
        degree += g[root].size();
        maxDegree = max(maxDegree, int(g[root].size()));
        fill(hops.begin(), hops.end(), -1);
        hops[root] = 0;
        queue[0] = root;
        int tail = 1;
        for (int i = 0; i < tail; ++i) {
            int node = queue[i];
            for (int other : g[node]) {
                if (hops[other] != -1) continue;
                hops[other] = hops[node]+1;
                total += hops[other];
                queue[tail++] = other;
            }
        }
        if (tail != devices || hops[queue[1]] != 1) throw logic_error("invalid reachability");
        furthest[root] = hops[queue.back()];
    }
    sort(furthest.begin(), furthest.end());
    cout << model << ',' << target << ',' << seed << ',' << degree/double(devices) << ','
         << maxDegree << ',' << total/(double(devices)*(devices-1)) << ','
         << accumulate(furthest.begin(), furthest.end(), 0.0)/devices << ','
         << furthest[devices*95/100-1] << ',' << furthest.back() << endl;
}

int main() {
    cout << fixed << setprecision(5)
         << "model,target,seed,mean_degree,max_degree,mean_hops,mean_furthest,p95_furthest,max_hops" << endl;
    for (int seed : {1,2,3}) {
        for (int target : {4,6,7,8,9}) {
            measure(joining(target, mt19937(seed)), "joining", target, seed);
            measure(fixedDegree(target, mt19937(seed)), "fixed", target, seed);
        }
    }
}

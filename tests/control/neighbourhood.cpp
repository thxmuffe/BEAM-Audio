// Offline topology experiment. No Devices, media or networking are started.
#include <algorithm>
#include <iomanip>
#include <iostream>
#include <numeric>
#include <random>
#include <stdexcept>
#include <string>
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
// nearer callbacks win, all paths work, and retry only isolated joins after eight contacts.
// Target nine also assumes the runtime's eight-candidate cap is raised.
Graph joining(int target, mt19937 rng, int contacts = 1) {
    Graph g(devices);
    vector<int> seen(devices, -1);
    for (int id = 1; id < devices; ++id) {
        int needed = min(id, target);
        int group = 0;
        while (needed > 0 && (group < 8 || g[id].empty())) {
            int root = uniform_int_distribution<int>(0, id-1)(rng);
            if (seen[root] == id) continue;
            seen[root] = id;
            // Divide the target between the first contacts, then fill any gaps.
            int slots = group < contacts ? target/contacts + (group < target%contacts) : needed;
            ++group;
            struct Visit { int peer, parent, depth; };
            vector<Visit> queue{{root, -1, 0}};
            size_t i = 0;
            for (; i < queue.size() && needed && slots; ++i) {
                auto [peer, parent, depth] = queue[i];
                auto next = g[peer];
                if (int(next.size()) < 2*target) {
                    linkPeers(g, id, peer);
                    --needed;
                    --slots;
                }
                if (!needed || !slots || contacts == target || depth == 3) continue;
                next.erase(remove(next.begin(), next.end(), parent), next.end());
                shuffle(next.begin(), next.end(), rng);
                next.resize(min<size_t>(2, next.size()));
                for (int other : next) {
                    if (seen[other] == id) continue;
                    seen[other] = id;
                    queue.push_back({other, peer, depth+1});
                }
            }
            // Unused callbacks may still serve as later contacts.
            for (; i < queue.size(); ++i) seen[queue[i].peer] = -1;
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
    // Check reachability after losing a busiest relay.
    int lost = 0;
    while (int(g[lost].size()) != maxDegree) ++lost;
    fill(hops.begin(), hops.end(), -1);
    hops[lost] = 0;
    queue[0] = lost == 0 ? 1 : 0;
    hops[queue[0]] = 0;
    int reachable = 1;
    for (int i = 0; i < reachable; ++i)
        for (int peer : g[queue[i]])
            if (hops[peer] == -1) {
                hops[peer] = 0;
                queue[reachable++] = peer;
            }
    sort(furthest.begin(), furthest.end());
    cout << model << ',' << target << ',' << seed << ',' << degree/double(devices) << ','
         << maxDegree << ',' << total/(double(devices)*(devices-1)) << ','
         << accumulate(furthest.begin(), furthest.end(), 0.0)/devices << ','
         << furthest[devices*95/100-1] << ',' << furthest.back() << ',' << devices-1-reachable << endl;
}

int main(int argc, char **argv) {
    cout << fixed << setprecision(5)
         << "model,target,seed,mean_degree,max_degree,mean_hops,mean_furthest,p95_furthest,max_hops,unreachable_after_loss" << endl;
    for (int seed : {1,2,3}) {
        if (argc == 2 && string(argv[1]) == "--contacts") {
            for (int count : {1,2,3,7}) {
                string label = "contacts_" + to_string(count);
                measure(joining(7, mt19937(seed), count), label.c_str(), 7, seed);
            }
            continue;
        }
        for (int target : {4,6,7,8,9}) {
            measure(joining(target, mt19937(seed)), "joining", target, seed);
            measure(fixedDegree(target, mt19937(seed)), "fixed", target, seed);
        }
    }
}

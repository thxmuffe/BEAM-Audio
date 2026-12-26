#pragma once
#include <nlohmann/json.hpp>

namespace ba {
// In-memory control messages. The bridge encodes them as Erlang terms.
using json = nlohmann::json;
}  // namespace ba

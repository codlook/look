#pragma once

// The type predicates, once: is_int($v) needs no `use`, type::is_int($v) is the same test in the
// type:: module. The command line, the web tables and the module all read this list — the global
// forms used to be in the built-in table with no function behind them ("not linked").

#include "look/value.h"
#include <stdexcept>
#include <string>
#include <vector>

namespace look {

struct TypePredicate { const char* name; Value::Type type; };

inline const std::vector<TypePredicate>& type_predicates() {
    static const std::vector<TypePredicate> LIST = {
        {"is_null", Value::NONE}, {"is_int", Value::INT}, {"is_float", Value::FLOAT},
        {"is_string", Value::STRING}, {"is_bool", Value::BOOL}, {"is_array", Value::ARRAY},
        {"is_function", Value::BYTECODE_FN},   // the TYPE_OF opcode says "function" for it too
    };
    return LIST;
}

inline Value type_predicate(const std::string& shown_name, Value::Type type, const std::vector<Value>& args) {
    if (args.size() != 1)
        throw std::runtime_error(shown_name + "() expects 1 argument(s), got " + std::to_string(args.size()));
    return Value(args[0].type() == type);
}

} // namespace look

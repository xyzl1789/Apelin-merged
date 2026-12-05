// Generated source for Apelin's iOS-safe obfusheader compatibility subset.
// This implementation is local code: OBF/MAKEOBF support narrow string literals
// in C++14+, and deliberately omits keyword mutation, import hiding, inline
// assembly, fake signatures and other broad upstream features.

enum EmbeddedObfusheader {
    static let header = #"""
#ifndef APELIN_OBFUSHEADER_H
#define APELIN_OBFUSHEADER_H

#include <array>
#include <cstddef>
#include <cstdint>
#include <utility>

namespace apelin_obfus {
template <std::size_t N, unsigned char Key>
class Literal {
    std::array<unsigned char, N> encrypted_;

    template <std::size_t... Index>
    constexpr Literal(const char (&text)[N], std::index_sequence<Index...>)
        : encrypted_{{static_cast<unsigned char>(text[Index] ^ Key)...}} {}

public:
    constexpr explicit Literal(const char (&text)[N])
        : Literal(text, std::make_index_sequence<N>{}) {}

    const char *decrypt() const {
        static thread_local char clear[N];
        for (std::size_t index = 0; index < N; ++index) {
            clear[index] = static_cast<char>(encrypted_[index] ^ Key);
        }
        return clear;
    }
};
}

#define APELIN_OBF_LITERAL_KEY ((static_cast<unsigned>(__LINE__) * 131u + static_cast<unsigned>(__COUNTER__) * 17u) % 254u + 1u)
#define OBF(value) (::apelin_obfus::Literal<sizeof(value), static_cast<unsigned char>(APELIN_OBF_LITERAL_KEY)>(value).decrypt())
#define MAKEOBF(value) OBF(value)

#endif /* APELIN_OBFUSHEADER_H */
"""#
}

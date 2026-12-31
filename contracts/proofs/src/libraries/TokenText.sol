// TokenText: launch-time checks on token names and tickers. Both must be strict UTF-8. Tickers use an allowlist: A-Z, a-z, 0-9 and Chinese characters. Names accept any script and emoji, minus a blocklist of control, invisible, blank, direction and combining characters, with single inner ASCII spaces only. Look-alike letters and copied names cannot be detected on chain. Cost is bounded by the length limits. Exports library TokenText with isName(bytes) and isTicker(bytes).
// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

library TokenText {
    uint256 internal constant MAX_NAME_BYTES = 64; // 21 Chinese characters
    uint256 internal constant MAX_TICKER_BYTES = 32; // 10 Chinese characters
    uint256 private constant MALFORMED = type(uint256).max;

    function isTicker(bytes calldata s) internal pure returns (bool) {
        if (s.length == 0 || s.length > MAX_TICKER_BYTES) return false;
        uint256 c;
        for (uint256 i; i < s.length;) {
            (c, i) = _next(s, i);
            bool ok = (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A)
                || (c >= 0x3400 && c <= 0x4DBF) || (c >= 0x4E00 && c <= 0x9FFF);
            if (!ok) return false;
        }
        return true;
    }

    function isName(bytes calldata s) internal pure returns (bool) {
        if (s.length == 0 || s.length > MAX_NAME_BYTES) return false;
        if (s[0] == 0x20 || s[s.length - 1] == 0x20) return false;
        uint256 c;
        uint256 previous;
        for (uint256 i; i < s.length;) {
            (c, i) = _next(s, i);
            if (_blocked(c) || (c == 0x20 && previous == 0x20)) return false;
            previous = c;
        }
        return true;
    }

    /// @dev Code points, plus MALFORMED, that never appear in a name.
    function _blocked(uint256 c) private pure returns (bool) {
        if (c < 0x20 || (c >= 0x7F && c <= 0xA0)) return true; // controls, no-break space
        if (c < 0x300) return c == 0xAD; // soft hyphen
        if (c < 0x2000) {
            return c <= 0x36F // combining marks, grapheme joiner
                || (c >= 0x483 && c <= 0x489) // Cyrillic combining marks
                || c == 0x61C || c == 0x115F || c == 0x1160 || c == 0x1680 || c == 0x17B4 || c == 0x17B5
                || (c >= 0x180B && c <= 0x180F) || (c >= 0x1AB0 && c <= 0x1AFF) || (c >= 0x1DC0 && c <= 0x1DFF);
        }
        if (c < 0x3400) {
            return c <= 0x200F // spaces, zero width, direction marks
                || (c >= 0x2028 && c <= 0x202F) || (c >= 0x205F && c <= 0x206F) // separators, overrides, isolates
                || (c >= 0x20D0 && c <= 0x20FF) || c == 0x2800 || c == 0x3000 || c == 0x3164;
        }
        if (c < 0xE000) return false; // surrogates are already MALFORMED
        if (c < 0x10000) {
            return c <= 0xF8FF // private use
                || (c >= 0xFDD0 && c <= 0xFDEF) || (c >= 0xFE00 && c <= 0xFE0F) || (c >= 0xFE20 && c <= 0xFE2F)
                || c == 0xFEFF || c == 0xFFA0 || c >= 0xFFF0;
        }
        return c >= 0xE0000 // tags, variation selectors, private use, MALFORMED
            || (c & 0xFFFE) == 0xFFFE || (c >= 0x13430 && c <= 0x13455) || (c >= 0x1BCA0 && c <= 0x1BCA3)
            || (c >= 0x1D173 && c <= 0x1D17A) || c == 0x1D159 || c == 0x16FE4 || c == 0x1107F;
    }

    /// @dev Strict UTF-8: refuses truncated, overlong, surrogate and out-of-range sequences. Always moves forward.
    function _next(bytes calldata s, uint256 i) private pure returns (uint256 c, uint256 next) {
        c = uint8(s[i]);
        if (c < 0x80) return (c, i + 1);
        uint256 extra;
        uint256 min;
        if (c >= 0xC2 && c <= 0xDF) (extra, min, c) = (1, 0x80, c & 0x1F);
        else if (c >= 0xE0 && c <= 0xEF) (extra, min, c) = (2, 0x800, c & 0x0F);
        else if (c >= 0xF0 && c <= 0xF4) (extra, min, c) = (3, 0x10000, c & 0x07);
        else return (MALFORMED, i + 1);
        next = i + 1 + extra;
        if (next > s.length) return (MALFORMED, s.length);
        for (uint256 j = i + 1; j < next; ++j) {
            uint256 b = uint8(s[j]);
            if (b & 0xC0 != 0x80) return (MALFORMED, next);
            c = (c << 6) | (b & 0x3F);
        }
        if (c < min || c > 0x10FFFF || (c >= 0xD800 && c <= 0xDFFF)) c = MALFORMED;
    }
}

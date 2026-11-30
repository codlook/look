#include "look/dkim.h"
#include <stdexcept>
#include <sstream>
#include <algorithm>
#include <chrono>
#include <cstring>

#ifndef OPENSSL_NO_DEPRECATED_3_0
#  define OPENSSL_NO_DEPRECATED_3_0
#endif
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/bio.h>
#include <openssl/sha.h>
#include <openssl/err.h>

namespace look {

// ── Base64 (RFC 4648) ─────────────────────────────────────────────────────────

static const char B64[] =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

static std::string b64_encode(const unsigned char* data, size_t len) {
    std::string out;
    out.reserve(((len + 2) / 3) * 4);
    for (size_t i = 0; i < len; i += 3) {
        unsigned int v = ((unsigned int)data[i] << 16)
                       | (i+1 < len ? (unsigned int)data[i+1] << 8 : 0)
                       | (i+2 < len ? (unsigned int)data[i+2]      : 0);
        out += B64[(v >> 18) & 0x3F];
        out += B64[(v >> 12) & 0x3F];
        out += (i+1 < len) ? B64[(v >>  6) & 0x3F] : '=';
        out += (i+2 < len) ? B64[(v      ) & 0x3F] : '=';
    }
    return out;
}

static std::string b64_encode(const std::vector<unsigned char>& v) {
    return b64_encode(v.data(), v.size());
}

// ── SHA-256 digest ────────────────────────────────────────────────────────────

static std::vector<unsigned char> sha256_digest(const std::string& s) {
    std::vector<unsigned char> out(SHA256_DIGEST_LENGTH);
    SHA256(reinterpret_cast<const unsigned char*>(s.data()), s.size(), out.data());
    return out;
}

// ── Relaxed canonicalization (RFC 6376 §3.4) ─────────────────────────────────

// Header: lowercase name, unfold, compress whitespace in value
static std::string canon_header_relaxed(const std::string& name,
                                        const std::string& value) {
    std::string n = name;
    for (char& c : n) c = (char)std::tolower((unsigned char)c);

    // Unfold (remove CRLF followed by WSP)
    std::string v;
    v.reserve(value.size());
    for (size_t i = 0; i < value.size(); ++i) {
        if (i + 1 < value.size() && value[i] == '\r' && value[i+1] == '\n') {
            ++i; // skip \r\n
            // skip following WSP
            while (i+1 < value.size() &&
                   (value[i+1] == ' ' || value[i+1] == '\t')) ++i;
            v += ' '; continue;
        }
        v += value[i];
    }
    // Trim leading/trailing whitespace from value
    size_t s = v.find_first_not_of(" \t");
    size_t e = v.find_last_not_of(" \t");
    if (s == std::string::npos) v = "";
    else v = v.substr(s, e - s + 1);

    // Compress internal whitespace runs to single space
    std::string out;
    out.reserve(v.size());
    bool in_ws = false;
    for (char c : v) {
        if (c == ' ' || c == '\t') {
            if (!in_ws) { out += ' '; in_ws = true; }
        } else {
            out += c; in_ws = false;
        }
    }
    return n + ":" + out;
}

// Body, "relaxed" (RFC 6376 §3.4.4): in every line each run of spaces and tabs becomes ONE space and trailing ones
// go; empty lines at the end are dropped; each remaining line ends with CRLF; an empty body stays empty (the single
// CRLF is the rule of the "simple" form only). The runs inside a line were left as they were and an empty body became
// CRLF: a receiver computed another body hash, so the signature of any message with indented HTML, a double space or
// a tab did not verify (tests/dkim_sign_verify.py checks with an independent implementation).
static std::string canon_body_relaxed(const std::string& body) {
    std::istringstream ss(body);
    std::string line;
    std::vector<std::string> lines;
    while (std::getline(ss, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        std::string squeezed;
        squeezed.reserve(line.size());
        bool space = false;
        for (char c : line) {
            if (c == ' ' || c == '\t') { space = true; continue; }
            if (space) { squeezed += ' '; space = false; }   // a run at the end is never written
            squeezed += c;
        }
        lines.push_back(std::move(squeezed));
    }
    // Strip trailing empty lines
    while (!lines.empty() && lines.back().empty()) lines.pop_back();
    std::string out;
    for (auto& l : lines) out += l + "\r\n";
    return out;
}

// ── RSA-SHA256 sign via OpenSSL EVP ──────────────────────────────────────────

static std::vector<unsigned char> rsa_sha256_sign(const std::string& data,
                                                   const std::string& pem) {
    BIO* bio = BIO_new_mem_buf(pem.data(), (int)pem.size());
    if (!bio) throw std::runtime_error("dkim_sign: BIO_new_mem_buf failed");

    EVP_PKEY* pkey = PEM_read_bio_PrivateKey(bio, nullptr, nullptr, nullptr);
    BIO_free(bio);
    if (!pkey) {
        ERR_clear_error();
        throw std::runtime_error("dkim_sign: private key PEM parse error");
    }

    EVP_MD_CTX* ctx = EVP_MD_CTX_new();
    if (!ctx) { EVP_PKEY_free(pkey); throw std::runtime_error("dkim_sign: EVP_MD_CTX_new"); }

    if (EVP_DigestSignInit(ctx, nullptr, EVP_sha256(), nullptr, pkey) != 1 ||
        EVP_DigestSignUpdate(ctx, data.data(), data.size()) != 1) {
        EVP_MD_CTX_free(ctx); EVP_PKEY_free(pkey); ERR_clear_error();
        throw std::runtime_error("dkim_sign: DigestSign init/update error");
    }

    size_t sig_len = 0;
    EVP_DigestSignFinal(ctx, nullptr, &sig_len);
    std::vector<unsigned char> sig(sig_len);
    EVP_DigestSignFinal(ctx, sig.data(), &sig_len);
    sig.resize(sig_len);

    EVP_MD_CTX_free(ctx);
    EVP_PKEY_free(pkey);
    return sig;
}

// ── dkim_sign ─────────────────────────────────────────────────────────────────

std::string dkim_sign(const std::vector<DkimHeader>& headers,
                      const std::string& body,
                      const std::string& domain,
                      const std::string& selector,
                      const std::string& private_key_pem) {

    // 1. Canonicalize body → bh=
    std::string canon_body = canon_body_relaxed(body);
    auto bh_raw = sha256_digest(canon_body);
    std::string bh = b64_encode(bh_raw);

    // 2. Build h= tag (list of signed header names, lowercase)
    std::string h_tag;
    for (size_t i = 0; i < headers.size(); ++i) {
        std::string n = headers[i].name;
        for (char& c : n) c = (char)std::tolower((unsigned char)c);
        if (i > 0) h_tag += ":";
        h_tag += n;
    }

    // 3. Timestamp
    auto now = std::chrono::system_clock::now();
    long long ts = std::chrono::duration_cast<std::chrono::seconds>(
                       now.time_since_epoch()).count();

    // 4. Build DKIM-Signature header without b= value (RFC 6376 §3.5)
    std::string dkim_hdr =
        "v=1; a=rsa-sha256; c=relaxed/relaxed"
        "; d=" + domain +
        "; s=" + selector +
        "; t=" + std::to_string(ts) +
        "; h=" + h_tag +
        "; bh=" + bh +
        "; b=";

    // 5. Canonicalize signed headers (in order) + DKIM-Signature header (b= empty)
    std::string data_to_sign;
    for (auto& hdr : headers) {
        data_to_sign += canon_header_relaxed(hdr.name, hdr.value) + "\r\n";
    }
    // The DKIM-Signature header itself is the last signed header (with empty b=)
    data_to_sign += canon_header_relaxed("DKIM-Signature", dkim_hdr);

    // 6. RSA-SHA256 sign
    auto sig_bytes = rsa_sha256_sign(data_to_sign, private_key_pem);
    std::string b_val = b64_encode(sig_bytes);

    // 7. Fold b= value at 72 chars (RFC 6376 §3.5 SHOULD fold)
    std::string folded;
    for (size_t i = 0; i < b_val.size(); i += 72) {
        if (i > 0) folded += "\r\n\t";
        folded += b_val.substr(i, 72);
    }

    return "DKIM-Signature: " + dkim_hdr + folded;
}

} // namespace look

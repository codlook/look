// Signs messages with look::dkim_sign and writes them to files; tests/dkim_sign_verify.py checks them with an
// independent DKIM implementation (dkimpy). Usage: dkim_sign_test <private-key.pem> <out-dir>
#include "look/dkim.h"
#include <fstream>
#include <iterator>
#include <string>
#include <vector>

int main(int argc, char** argv) {
    if (argc < 3) return 2;
    std::ifstream k(argv[1]);
    std::string key((std::istreambuf_iterator<char>(k)), std::istreambuf_iterator<char>());
    struct Case { const char* name; std::string subject; std::string body; };
    const std::vector<Case> cases = {
        {"plain", "x", "hello\r\nworld\r\n"},
        {"two_spaces", "x", "hello  world\r\n"},
        {"tab_in_line", "x", "a\tb\r\n"},
        {"mixed_space_and_tab", "x", "a \t \t b\r\n"},
        {"trailing_space", "x", "hello   \r\nagain\t\r\n"},
        {"indented_html", "x", "<html>\r\n    <body>\r\n\t<p>Hi</p>\r\n    </body>\r\n</html>\r\n"},
        {"empty_lines_at_end", "x", "hello\r\n\r\n\r\n"},
        {"blank_lines_inside", "x", "a\r\n\r\n  \r\nb\r\n"},
        {"no_final_line_end", "x", "hello"},
        {"empty_body", "x", ""},
        {"only_line_ends", "x", "\r\n\r\n"},
        {"spaces_in_subject", "a   long \t subject", "hello\r\n"},
        {"utf8", "Merhaba", "Türkçe  içerik\r\n"},
    };
    for (const auto& c : cases) {
        const std::vector<look::DkimHeader> h = {{"From", "a@example.com"}, {"Subject", c.subject}};
        std::string sig = look::dkim_sign(h, c.body, "example.com", "mail", key);
        std::ofstream out(std::string(argv[2]) + "/" + c.name + ".eml", std::ios::binary);
        out << sig << "\r\n" << "From: a@example.com\r\nSubject: " << c.subject << "\r\n\r\n" << c.body;
    }
    return 0;
}

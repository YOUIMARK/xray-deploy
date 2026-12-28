#!/usr/bin/env python3
"""确定性性质测试: 分享链接解析/收集与 Shell URL 编码的跨语言契约。"""

import base64
import importlib.util
import json
import os
import random
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import urllib.parse
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent
SPEC = importlib.util.spec_from_file_location("outbound_link", ROOT / "support" / "outbound_link.py")
MODULE = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(MODULE)

CASES = max(1, int(os.environ.get("PROPERTY_CASES", "120")))
SEED = int(os.environ.get("PROPERTY_SEED", "0x5EED"), 0)
RNG = random.Random(SEED)
UUID = "11111111-1111-4111-8111-111111111111"

CHECKS = []


def check(name, condition, detail=""):
    CHECKS.append((name, bool(condition), detail))


def tag_value():
    alphabet = list("abcXYZ019 -_%#?&=;,:@/()[]{}") + ["节点", "测试", "🚀", "://", "%2F"]
    return "".join(RNG.choice(alphabet) for _ in range(RNG.randint(0, 18)))


def quote_tag(value):
    return urllib.parse.quote(value, safe="")


def host_value():
    pool = [
        "example.com",
        "sub.example.net",
        "xn--fiqs8s.example",
        "127.0.0.1",
        "2001:db8::1",
    ]
    return RNG.choice(pool)


def authority(host, port):
    rendered = "[%s]" % host if ":" in host else host
    return "%s:%d" % (rendered, port)


def make_link(protocol, tag=None):
    tag = tag_value() if tag is None else tag
    port = RNG.randint(1, 65535)
    if protocol == "vless":
        return "vless://%s@%s?encryption=none&security=tls&sni=example.com&type=tcp#%s" % (
            UUID, authority(host_value(), port), quote_tag(tag)
        )
    if protocol == "trojan":
        return "trojan://p%%40ss@%s?security=tls&sni=example.com#%s" % (
            authority(host_value(), port), quote_tag(tag)
        )
    if protocol == "ss":
        userinfo = base64.b64encode(("aes-128-gcm:pass-%d" % port).encode()).decode()
        return "ss://%s@%s#%s" % (userinfo, authority(host_value(), port), quote_tag(tag))
    if protocol == "socks":
        password = "pass-%d" % port
        return "socks5://u%%40x:%s@%s#%s" % (password, authority(host_value(), port), quote_tag(tag))
    if protocol == "hysteria2":
        return "hysteria2://pass-%d@%s?sni=example.com#%s" % (
            port, authority(host_value(), port), quote_tag(tag)
        )
    raise AssertionError(protocol)


PROTOCOLS = ("vless", "trojan", "ss", "socks", "hysteria2")
SEPARATORS = ("\n", "\n\n", " ", "\t", ", ", ";", "，", "；", "\r\n")


def test_single_canonical_link_with_scheme_in_tag():
    # 生成器会百分号编码 tag，因此规范链接不会把裸 "://" 写进 fragment；
    # 这样既保留 tag 原值，也不与“无分隔符拼接多条链接”的兼容契约冲突。
    tag = "tag-vless://nested"
    link = make_link("vless", tag)
    try:
        parsed = MODULE.parse_link(link)
        check("编码后的 fragment:// 单链接可解析", parsed["tag"] == tag, repr(parsed.get("tag")))
        collected = MODULE.collect_links(link)
        check("编码后的 fragment:// 不被拆成两条", collected == [link], repr(collected))
    except Exception as error:  # noqa: BLE001 - 测试需要报告任何异常
        check("编码后的 fragment:// 单链接可解析", False, repr(error))
        check("编码后的 fragment:// 不被拆成两条", False, repr(error))


def test_separator_groups():
    for _ in range(CASES):
        links = [make_link(RNG.choice(PROTOCOLS)) for _ in range(RNG.randint(1, 5))]
        separator = RNG.choice(SEPARATORS)
        text = separator.join(links)
        try:
            collected = MODULE.collect_links(text)
            check(
                "分隔符分组的链接顺序与内容不变",
                collected == links,
                "sep=%r\nwant=%r\ngot=%r" % (separator, links, collected),
            )
            again = MODULE.collect_links("\n".join(collected))
            check("collect_links 幂等", again == collected, "first=%r\nsecond=%r" % (collected, again))
        except Exception as error:  # noqa: BLE001
            check("分隔符分组的链接顺序与内容不变", False, "sep=%r error=%r" % (separator, error))
            check("collect_links 幂等", False, repr(error))


def test_nested_base64():
    links = [make_link("vless"), make_link("socks")]
    text = "\n".join(links)
    for level in range(1, 4):
        encoded = text
        for _ in range(level):
            encoded = base64.b64encode(encoded.encode()).decode()
        try:
            collected = MODULE.collect_links(encoded)
            check("Base64 嵌套 %d 层" % level, collected == links, repr(collected))
        except Exception as error:  # noqa: BLE001
            check("Base64 嵌套 %d 层" % level, False, repr(error))


def test_parse_batch_preserves_tags():
    for _ in range(max(10, CASES // 4)):
        links = [make_link(RNG.choice(PROTOCOLS)) for _ in range(RNG.randint(1, 6))]
        expected_tags = [MODULE.parse_link(link)["tag"] for link in links]
        payload = MODULE.parse_batch("\n".join(links))
        got_tags = [item["tag"] for item in payload["links"]]
        check("parse_batch 数量/顺序/tag", got_tags == expected_tags, "%r != %r" % (got_tags, expected_tags))
        check("parse_batch 不跳过合法链接", payload["skipped"] == [], repr(payload["skipped"]))


def test_parser_total_function():
    alphabet = list("vless://trojan://hysteria2://ss://socks5://@[]:%#?&=/，；。 \t-_.~abcXYZ019中文🚀")
    for _ in range(CASES * 2):
        value = "".join(RNG.choice(alphabet) for _ in range(RNG.randint(0, 80)))
        try:
            result = MODULE.parse_link(value)
        except MODULE.ParseError:
            continue
        except Exception as error:  # noqa: BLE001
            check("parse_link 只抛 ParseError", False, "input=%r error=%r" % (value, error))
            return
        required = {"tag", "protocol", "server", "port", "outbound"}
        check("合法解析结果字段完整", required <= set(result), repr(result))
        if not required <= set(result):
            return
    check("parse_link 只抛 ParseError", True)


def rejects_link(link):
    try:
        MODULE.parse_link(link)
    except MODULE.ParseError:
        return True
    return False


def test_socks_credential_encodings():
    # d35aa9c, 1f96694, 306842d, 512a761: 认证分段、编码分隔符和 Base64 斜杠。
    for _ in range(CASES):
        suffix = "".join(RNG.choices("a:/@%+#?中", k=RNG.randrange(12)))
        user = "us"
        secret = "ab?" + suffix  # "us:ab?" 末尾的 Base64 字符是 /。
        target = authority(host_value(), RNG.randint(1, 65535))
        encoded_user = user + ":" + suffix
        auth_blob = base64.b64encode(f"{user}:{secret}".encode()).decode()
        for auth, expected_user in (
            (f"{quote_tag(encoded_user)}:{quote_tag(secret)}", encoded_user),
            (quote_tag(f"{user}:{secret}"), user),
            (auth_blob.replace("=", "%3D"), user),
        ):
            link = f"socks5://{auth}@{target}"
            settings = MODULE.parse_link(link)["outbound"]["settings"]
            actual = settings.get("user"), settings.get("pass")
            check("SOCKS 认证编码保持同一凭据", actual == (expected_user, secret), repr(link))
        control = f"socks5://{user}:{quote_tag(secret)}/@{target}"
        check("SOCKS 普通凭据拒绝裸斜杠", rejects_link(control), repr(control))


def test_cleartext_transport_vision_requires_encryption():
    # 0b17710: security=none 时仍允许 VLESS 内置加密携带 Vision。
    # 用 xray vlessenc 生成的 X25519 客户端参数，仅供测试。
    encryption = "mlkem768x25519plus.native.0rtt.sq7TiaEuYhiNAM6RLboEGSWTppqlQl0_MNPWHRbuXBU"
    for _ in range(CASES):
        target = authority(host_value(), RNG.randint(1, 65535))
        transport, expected_network = RNG.choice((("tcp", "raw"), ("xhttp&mode=auto&path=%2Fapi", "xhttp")))
        flow = RNG.choice(("xtls-rprx-vision", "xtls-rprx-vision-udp443"))
        link = f"vless://{UUID}@{target}?security=none&type={transport}&flow={flow}&encryption="
        outbound = MODULE.parse_link(link + quote_tag(encryption))["outbound"]
        settings, stream = outbound["settings"], outbound["streamSettings"]
        check("VLESS Vision 保留内置加密与传输", (
            settings["flow"], settings["encryption"], stream["security"], stream.get("network", "raw")
        ) == (flow, encryption, "none", expected_network), repr(outbound))
        check("VLESS Vision 拒绝无加密链路", rejects_link(link + "none"), link)


def test_fullwidth_punctuation_boundary():
    # 9e34dcd, b603e1d, 8634775, 29e59ec: 全角标点同时可能是 tag 内容或链接分隔符。
    for _ in range(CASES):
        suffix = "".join(RNG.choices("测试，；", k=RNG.randrange(1, 8))) + RNG.choice("，；")
        first = make_link(RNG.choice(PROTOCOLS), "") + "节点" + suffix
        second = make_link(RNG.choice(PROTOCOLS), "next")
        delimiter = RNG.choice("，；") + RNG.choice(("", " ", "\t", "\u3000"))
        actual = MODULE.collect_links(first + delimiter + second)
        check("全角标点只切分后一条链接", actual == [first, second], repr(actual))


def shell_percent_encode(values):
    bash = shutil.which("bash")
    jq = shutil.which("jq")
    if not bash or not jq:
        return None
    script = r'''
set -u
. "$1/lib/00-common.sh"
jq -r '.[]' | while IFS= read -r value; do
    _url_encode "$value"
    printf '\n'
done
'''
    completed = subprocess.run(
        [bash, "-c", script, "bash", str(ROOT)],
        input=json.dumps(values),
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if completed.returncode != 0:
        raise RuntimeError(completed.stderr)
    return completed.stdout.splitlines()


def test_shell_url_encode_roundtrip():
    if os.name == "nt":
        check("Shell/Python URL 编码往返", True, "skipped: Windows host")
        return
    values = [
        "",
        "abcXYZ019-._~",
        "a b",
        "100%",
        "a+b",
        "a/b?c#d&e=f",
        "用户名",
        "🚀 emoji",
        "a@b:c",
        "%2F",
    ]
    for _ in range(max(10, CASES // 4)):
        values.append(tag_value().replace("\n", ""))
    values = [value for value in values if "\x00" not in value and all(ord(ch) >= 0x20 for ch in value)]
    try:
        encoded = shell_percent_encode(values)
        if encoded is None:
            check("Shell/Python URL 编码往返", True, "skipped: bash/jq unavailable")
            return
        check("Shell URL 编码数量", len(encoded) == len(values), "%d != %d" % (len(encoded), len(values)))
        pattern = re.compile(r"^(?:[A-Za-z0-9._~-]|%[0-9A-F]{2})*$")
        for value, token in zip(values, encoded):
            check("Shell URL 编码字符集", pattern.fullmatch(token) is not None, token)
            check(
                "Shell/Python URL 编码往返",
                MODULE.percent_decode(token) == value,
                "value=%r token=%r" % (value, token),
            )
    except Exception as error:  # noqa: BLE001
        check("Shell/Python URL 编码往返", False, repr(error))


def shell_examples(name, commands, prelude=""):
    """在单个 Bash 进程中执行生产函数。每条命令恰好产生一行，连同输入报告反例。"""
    with tempfile.TemporaryDirectory() as tmp:
        script = """
set -u
. lib/00-common.sh
. lib/30-geo.sh
. lib/50-nodes.sh
NODES_DIR="$1/nodes"
CONFIG_DIR="$1/conf"
mkdir "$NODES_DIR" "$CONFIG_DIR" || exit 1
""" + prelude + "\n" + "\n".join(cmd for cmd, _ in commands)
        result = subprocess.run(["bash", "-s", "--", tmp], cwd=ROOT, input=script,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    lines = result.stdout.splitlines()
    check(name + " 输出行数", result.returncode == 0 and len(lines) == len(commands),
          f"{len(lines)}/{len(commands)} {result.stderr[-400:]}")
    for (cmd, expected), actual in zip(commands, lines):
        check(name, actual == expected, f"{cmd!r}: {actual!r} != {expected!r}")


def test_hop_intervals():
    # f96f985、08cdc9a、dfcde5d、d1c79af。独立按端口集合求交，含端点相等、相邻和退化区间。
    examples = []
    for _ in range(CASES):
        lo = RNG.choice([1, RNG.randint(2, 65490), 65490])
        a, b, c, d = [lo + RNG.randrange(46) for _ in range(4)]
        a, b = sorted((a, b))
        c, d = sorted((c, d))
        common = set(range(a, b + 1)).intersection(range(c, d + 1))
        meta = json.dumps({"hop_ranges": f"{a}-{b}"})
        examples.append((f"echo '{meta}' > \"$NODES_DIR/a.json\"; "
                         f"_range_hits_other_udp self 443 {c}:{d}; echo $?", "0" if common else "1"))
        expected = "bad" if common else " ".join(str(x) if x == y else f"{x}:{y}"
                                                for x, y in [(a, b), (c, d)])
        examples.append((f"_parse_hop_ranges '{a}-{b}，{c}-{d}' || echo bad", expected))
    examples.append(('echo \'{"hop_ranges":"1,5-6"}\' > "$NODES_DIR/a.json"; '
                     '_port_in_hop_ranges 65535 self; echo $?', "1"))
    broken = ["", "  ", "{}{}", "[]", "{", "null"]
    for value in [False, None, "", " ", ",,", "1,*", "0", "65536", "2-1", "1-2-3", "1\0", [], {}]:
        broken.append(json.dumps({"hop_ranges": value}))
    for raw in broken:
        examples.append((f"printf %s {shlex.quote(raw)} > \"$NODES_DIR/b.json\"; "
                         "_port_in_hop_ranges 65535 self; echo $?", "0"))
    shell_examples("跳跃区间闭区间与损坏文件", examples,
                   'echo \'{"hop_ranges":"1-65535"}\' > "$NODES_DIR/self.json"')


def test_route_choices_and_deletion():
    # b1cd26b、a772d1f。入站去重排序，出站保序。删除只匹配完整标签，保持无关项的顺序。
    cases = []
    for _ in range(max(10, CASES // 4)):
        tags = [RNG.choice(["a", "aa", "节点", "x y", "-v", "a\\b", "🛰", "x%y"]) for _ in range(8)]
        tags.append("reality-tunnel-node.123")
        inputs = sorted(set(tags[:-1]))
        rules, keep = [], []
        removed = RNG.choice(inputs)
        for i in range(8):
            refs = RNG.sample(tags, RNG.randint(1, 3))
            rules.append({"inboundTag": refs if i % 2 else ",".join(refs), "ruleTag": str(i)})
            if removed not in refs:
                keep.append(str(i))
        config = {"inbounds": [{"tag": x} for x in tags], "outbounds": [{"tag": x} for x in tags],
                  "routing": {"rules": rules}}
        setup = f"printf %s {shlex.quote(json.dumps(config))} > \"$CONFIG_DIR/config.json\"; "
        for direction, options in [("inbound", inputs), ("outbound", tags)]:
            idx = RNG.randrange(len(options))
            cases.append((setup + f"_route_pick_{direction} <<< 00{idx+1} || echo bad", options[idx]))
        cases.append((f"_delete_inbounds_and_routes {shlex.quote(removed)} | "
                      "jq -cr '[[.inbounds[].tag], [.routing.rules[].ruleTag]]'",
                      json.dumps([[x for x in tags if x != removed], keep], ensure_ascii=False, separators=(",", ":"))))
    for bad in ["foo\nbar", "foo\x1b[2J", "foo\0bar"]:
        config = json.dumps({"outbounds": [{"tag": bad}]})
        cases.append((f"printf %s {shlex.quote(config)} > \"$CONFIG_DIR/config.json\"; "
                      "_route_pick_outbound <<< 1 || echo bad", "bad"))
    shell_examples("路由菜单和删除", cases, '_mutate_config() { _config_jq "$@"; }')


def main():
    tests = [
        test_single_canonical_link_with_scheme_in_tag,
        test_separator_groups,
        test_nested_base64,
        test_parse_batch_preserves_tags,
        test_parser_total_function,
        test_socks_credential_encodings,
        test_cleartext_transport_vision_requires_encryption,
        test_fullwidth_punctuation_boundary,
        test_shell_url_encode_roundtrip,
        test_hop_intervals,
        test_route_choices_and_deletion,
    ]
    for test in tests:
        try:
            test()
        except Exception as error:  # noqa: BLE001 - 保留完整失败上下文
            check(test.__name__, False, repr(error))
    failed = [item for item in CHECKS if not item[1]]
    for name, ok, detail in failed[:20]:
        print("FAIL - %s" % name)
        if detail:
            print(detail)
    print("property: %d passed, %d failed (cases=%d seed=%#x)" % (
        len(CHECKS) - len(failed), len(failed), CASES, SEED
    ))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())

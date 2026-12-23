RUYI = ruyi_plugin_rev(1)

load("ruyi-plugin://internal-device-provisioner-common", _no_blkdevs="need_host_blkdevs_none")
load("ruyi-plugin://internal-i18n-compat", _msg="msg")

_messages = RUYI.load_toml("messages.toml")

# Raw blocks are cut on this boundary so every chunk maps to whole dd blocks.
_ALIGN = 4096
# Match TitanFlasher's 4 MiB read block size when offset and length are aligned.
_READ_BLOCK = 4 * 1024 * 1024
_HEX_DIGITS = "0123456789abcdefABCDEF"

_PACK_CHUNK_SH = (
    'rm -f "$8"; '
    '{ dd if="$1" bs="$2" skip="$3" count="$4" || echo $? > "$8"; } | "$5" -"$6" > "$7"; '
    'rc=$?; '
    'if [ -s "$8" ]; then exit "$(cat "$8")"; fi; '
    'exit "$rc"'
)


def _m(key):
    entry = _messages[key]
    if hasattr(RUYI, "has_feature") and RUYI.has_feature("i18n-v1"):
        locale = RUYI.i18n.locale.split(".", 1)[0].replace("-", "_")
        if locale in entry:
            return entry[locale]
        if locale.startswith("zh") and "zh_CN" in entry:
            return entry["zh_CN"]
    return entry["en_US"]


def _is_hex(text):
    if not text:
        return False
    for i in range(len(text)):
        if text[i] not in _HEX_DIGITS:
            return False
    return True


def _getvar(name, sudo):
    argv = ["sudo", "fastboot"] if sudo else ["fastboot"]
    status, output = RUYI.call_subprocess_argv(argv + ["getvar", name], capture_output=True)
    RUYI.log.D("getvar {} (status {}): {}".format(name, status, output))
    if "FAILED (remote:" in output:
        return ""
    # fastboot answers with the value in an INFO line, in the final OKAY
    # payload, or not at all, and host-side noise such as macOS pipe warnings
    # can make the exit status unreliable. Take the answer from the output.
    answered = False
    for line in output.splitlines():
        key, sep, value = line.partition(":")
        if not sep:
            continue
        key = key.strip()
        if key.startswith("(bootloader)"):
            key = key[len("(bootloader)"):].strip()
        if key == name:
            answered = True
            if value.strip():
                return value.strip()
    return "" if answered else None


def _run(argv):
    return RUYI.call_subprocess_argv(argv)


def _capture(argv):
    return RUYI.call_subprocess_argv(argv, capture_output=True)


def _file_size(path):
    status, output = _capture(["wc", "-c", path])
    if status != 0:
        return None
    for token in output.split():
        if token.isdigit():
            return int(token)
    return None


def _is_android_sparse(path):
    # Android sparse header magic is 0xed26ff3a (little-endian: 3a ff 26 ed).
    status, output = _capture(["od", "-An", "-tx1", "-N4", path])
    if status != 0:
        return False
    return output.lower().split() == ["3a", "ff", "26", "ed"]


def _download_limit(sudo):
    value = _getvar("max-download-size", sudo)
    if not value:
        return None
    limit = None
    if value.startswith("0x") or value.startswith("0X"):
        if _is_hex(value[2:]):
            limit = int(value[2:], 16)
    elif value.isdigit():
        limit = int(value)
    if limit == None or limit < 2 * _ALIGN:
        return None
    return limit


def _make_tmpdir():
    status, output = _capture(["mktemp", "-d"])
    if status != 0:
        return None
    return output.strip() or None


def _gzip_level(value):
    if value.startswith("gzip-") and len(value) == 6 and value[5] in "123456789":
        return int(value[5])
    return 0


def _parse_partition_table(text):
    """Extract (format, [(name, image, gzip_level), ...]) from a SpacemiT partition JSON."""
    tokens = []
    n = len(text)
    i = 0
    for _ in range(n):
        if i >= n:
            break
        ch = text[i]
        if ch in " \t\r\n":
            i += 1
        elif ch in "{}[]:,":
            tokens.append((ch, ch))
            i += 1
        elif ch == '"':
            i += 1
            chars = []
            escaped = False
            for _ in range(n):
                if i >= n:
                    break
                c = text[i]
                i += 1
                if escaped:
                    chars.append(c)
                    escaped = False
                elif c == "\\":
                    escaped = True
                elif c == '"':
                    break
                else:
                    chars.append(c)
            tokens.append(("str", "".join(chars)))
        else:
            start = i
            for _ in range(n):
                if i >= n or text[i] in " \t\r\n{}[]:,\"":
                    break
                i += 1
            tokens.append(("lit", text[start:i]))

    fmt = ""
    entries = []
    depth = 0
    in_partitions = False
    partitions_depth = 0
    cur_name = ""
    cur_images = []
    cur_compress = ""
    tlen = len(tokens)
    t = 0
    for _ in range(tlen):
        if t >= tlen:
            break
        kind, val = tokens[t]
        if kind == "{":
            depth += 1
            if in_partitions and depth == partitions_depth + 1:
                cur_name = ""
                cur_images = []
                cur_compress = ""
        elif kind == "}":
            if in_partitions and depth == partitions_depth + 1:
                if cur_name and cur_images:
                    lvl = _gzip_level(cur_compress)
                    for img in cur_images:
                        if img:
                            entries.append((cur_name, img, lvl))
            depth -= 1
        elif kind == "]":
            if in_partitions and depth == partitions_depth:
                in_partitions = False
        elif kind == "str" and t + 2 < tlen and tokens[t + 1][0] == ":":
            next_kind, next_val = tokens[t + 2]
            if depth == 1 and val == "format" and next_kind == "str":
                fmt = next_val
                t += 2
            elif depth == 1 and val == "partitions" and next_kind == "[":
                in_partitions = True
                partitions_depth = depth
                t += 2
            elif in_partitions and depth == partitions_depth + 1:
                if next_kind == "str":
                    if val == "name":
                        cur_name = next_val
                    elif val == "image":
                        cur_images = [next_val]
                    elif val == "compress":
                        cur_compress = next_val
                    t += 2
                elif val == "image" and next_kind == "[":
                    cur_images = []
                    t += 3
                    for _ in range(tlen):
                        if t >= tlen or tokens[t][0] == "]":
                            break
                        if tokens[t][0] == "str":
                            cur_images.append(tokens[t][1])
                        t += 1
        t += 1
    return fmt, entries


def _strip_yaml_comment(line):
    in_sq = False
    in_dq = False
    out = []
    for i in range(len(line)):
        ch = line[i]
        if ch == "'" and not in_dq:
            in_sq = not in_sq
        elif ch == '"' and not in_sq:
            in_dq = not in_dq
        elif ch == "#" and not in_sq and not in_dq:
            break
        out.append(ch)
    return "".join(out)


def _unquote_yaml(val):
    s = val.strip()
    if len(s) >= 2 and ((s[0] == "'" and s[-1] == "'") or (s[0] == '"' and s[-1] == '"')):
        return s[1:-1]
    return s


def _parse_inline_list(val):
    s = val.strip()
    if not (s.startswith("[") and s.endswith("]")):
        return []
    inner = s[1:-1].strip()
    if not inner:
        return []
    return [_unquote_yaml(item) for item in inner.split(",") if item.strip()]


def _parse_fastboot_yaml(text):
    """Parse the actions list from a SpacemiT TitanFlasher fastboot.yaml."""
    actions = []
    in_actions = False
    cur = None
    in_list_key = ""
    ignore_indent = -1
    for raw_line in text.splitlines():
        cleaned = _strip_yaml_comment(raw_line).rstrip()
        if not cleaned.strip():
            continue
        stripped = cleaned.lstrip()
        indent = len(cleaned) - len(stripped)
        if not in_actions:
            if indent == 0 and stripped == "actions:":
                in_actions = True
            continue
        if indent == 0:
            break
        if stripped.startswith("- ") and stripped.endswith(":") and ":" not in stripped[2:-1]:
            if cur != None:
                actions.append(cur)
            cur = {"type": stripped[2:-1].strip(), "relate_partition": []}
            in_list_key = ""
            ignore_indent = -1
            continue
        if cur == None:
            continue
        if ignore_indent >= 0:
            if indent > ignore_indent:
                continue
            ignore_indent = -1
        if in_list_key and stripped.startswith("- "):
            cur[in_list_key].append(_unquote_yaml(stripped[2:]))
            continue
        in_list_key = ""
        key, sep, val = stripped.partition(":")
        if not sep:
            continue
        key = key.strip()
        val = val.strip()
        if key == "timeout":
            ignore_indent = indent
        elif key == "relate_partition":
            if val:
                cur["relate_partition"] = _parse_inline_list(val)
            else:
                in_list_key = "relate_partition"
        elif key == "skip_fail":
            cur["skip_fail"] = (val.lower() == "true")
        elif key == "retry":
            cur["retry"] = int(val) if val.isdigit() else 0
        else:
            cur[key] = _unquote_yaml(val)
    if cur != None:
        actions.append(cur)
    return actions


def _eval_skip_when(expr, temp, vars_map):
    if not expr:
        return False
    e = expr.strip()
    neg = False
    if e.startswith("not "):
        neg = True
        e = e[4:].strip()
    if e.startswith("temp."):
        val = temp.get(e[5:], "")
    elif e.startswith("vars."):
        val = vars_map.get(e[5:], "")
    else:
        val = temp.get(e, vars_map.get(e, ""))
    truthy = bool(val)
    return (not truthy) if neg else truthy


def _parse_size_mb(size):
    s = size.strip()
    if not s:
        return 0
    last = s[-1]
    if last == "G" or last == "g":
        num = s[:-1]
        return int(num) * 1024 if num.isdigit() else 0
    if last == "M" or last == "m":
        num = s[:-1]
        return int(num) if num.isdigit() else 0
    return int(s) if s.isdigit() else 0


def _table_candidates(paths, table):
    result = []
    if table in paths:
        result.append(paths[table])
    prefix = table + "_"
    for key in sorted(paths.keys()):
        if key.startswith(prefix):
            result.append(paths[key])
    return result


def _select_table(candidates, size, prefix="partition_", suffix=".json", table_dir=""):
    """Select the best matching partition table from candidate paths or table_dir.

    Mirrors TitanFlasher's MultiFlashAction.BuildFlashActions:
    1. Exact filename match: <prefix><size><suffix>
    2. Downward power-of-two fallback in MiB (<prefix><cand>M<suffix>) down to
       2M for sizes <= 32M or 64M for sizes > 32M, preferring the largest match.
    """
    by_name = {}
    for path in candidates:
        by_name[path.rsplit("/", 1)[-1]] = path

    def probe(name):
        if name in by_name:
            return by_name[name]
        if table_dir:
            disk = table_dir + "/" + name
            if _file_size(disk) != None:
                return disk
        return None

    matched = probe(prefix + size + suffix)
    if matched != None:
        return matched
    size_mb = _parse_size_mb(size)
    if size_mb <= 0:
        return None
    min_mb = 2 if size_mb <= 32 else 64
    cand = 1
    for _ in range(62):
        if cand * 2 > size_mb:
            break
        cand = cand * 2
    for _ in range(62):
        if cand < min_mb:
            break
        matched = probe(prefix + str(cand) + "M" + suffix)
        if matched != None:
            return matched
        cand = cand // 2
    return None


def _resolve_image_path(table_path, image):
    if image.startswith("/") or "/" not in table_path:
        return image
    return table_path.rsplit("/", 1)[0] + "/" + image


def _resolve_recipe_file(file_arg, yaml_path, paths):
    for p in paths.values():
        if p == file_arg or p.endswith("/" + file_arg):
            return p
    return _resolve_image_path(yaml_path, file_arg)


def _read_table_writes(table, table_path):
    status, output = _capture(["cat", table_path])
    if status != 0:
        return None
    fmt, entries = _parse_partition_table(output)
    if not entries:
        return None
    target = fmt or table
    writes = [(target, table_path, 0)]
    for name, image, level in entries:
        writes.append((name, _resolve_image_path(table_path, image), level))
    return writes


def _run_with_retry(run, args, retries):
    status = 1
    for attempt in range(retries + 1):
        status = run(*args)
        if status == 0:
            break
        if attempt < retries:
            RUYI.sleep(1.0)
    return status


def _stage(run, path, retries=0):
    RUYI.log.I(_m("stage").format(path=path))
    status = _run_with_retry(run, ["stage", path], retries)
    if status == 0:
        status = run("continue")
    if status == 0:
        RUYI.sleep(1.0)
    return status


def _gzip_cmd():
    status, _ = _capture(["sh", "-c", "command -v pigz >/dev/null 2>&1"])
    return "pigz" if status == 0 else "gzip"


def _is_usb_superspeed(sudo):
    argv = ["sudo", "fastboot"] if sudo else ["fastboot"]
    status, output = _capture(argv + ["devices", "-l"])
    if status != 0:
        return False
    usb_devs = []
    for line in output.splitlines():
        for tok in line.split():
            if tok.startswith("usb:"):
                dev = tok[4:]
                if dev and "/" not in dev and ".." not in dev:
                    usb_devs.append(dev)
                break
    if len(usb_devs) != 1:
        return False
    status, speed = _capture(["cat", "/sys/bus/usb/devices/" + usb_devs[0] + "/speed"])
    if status != 0:
        return False
    s = speed.strip()
    return s.isdigit() and int(s) >= 5000


def _flash_gzip(run, part, path, size, level, limit, tmpdir, compressor):
    """Send one image as independent gzip members sized to max-download-size.

    Mirrors TitanFlasher's FlashOps.flashWithGzip / GzipCompressor.compressReader:
    each chunk reads up to max-download-size raw bytes and streams them into one
    gzip member. The board decompresses each member and remembers how many bytes
    it has already written to the partition, so every member must be flashed
    under the same partition name and in order.
    """
    packed = tmpdir + "/chunk.gz"
    errfile = tmpdir + "/dd.err"
    capacity = limit // _ALIGN * _ALIGN
    offset = 0
    for _ in range(size // _ALIGN + 2):
        if offset >= size:
            break
        length = min(capacity, size - offset)
        sent = False
        for _ in range(64):
            if length <= 0:
                break
            if offset % _READ_BLOCK == 0 and (length % _READ_BLOCK == 0 or offset + length >= size):
                bs = _READ_BLOCK
            else:
                bs = _ALIGN
            blocks = (length + bs - 1) // bs
            status, output = _capture([
                "sh",
                "-c",
                _PACK_CHUNK_SH,
                "_",
                path,
                str(bs),
                str(offset // bs),
                str(blocks),
                compressor,
                str(level),
                packed,
                errfile,
            ])
            if status != 0:
                _run(["rm", "-f", packed, errfile])
                if output.strip():
                    RUYI.log.F(output.strip())
                return status
            packed_size = _file_size(packed)
            if packed_size == None:
                _run(["rm", "-f", packed, errfile])
                return 1
            if packed_size <= limit:
                RUYI.log.I(_m("gzip-chunk").format(
                    part=part,
                    level=level,
                    bytes=packed_size,
                    offset=offset,
                    size=size,
                ))
                status = run("flash", part, packed)
                _run(["rm", "-f", packed, errfile])
                if status != 0:
                    return status
                offset += length
                sent = True
                break
            # Too large for one download: halve the raw block and compress again.
            _run(["rm", "-f", packed, errfile])
            next_length = length // 2 // _ALIGN * _ALIGN
            if next_length == 0 and length > _ALIGN:
                next_length = _ALIGN
            length = next_length
        if not sent:
            RUYI.log.F(_m("gzip-limit").format(img_path=path, part=part))
            return 1
    return 0


def _write(run, writes, limit, tmpdir, compressor="gzip", retries=0):
    for part, path, level in writes:
        if level and limit and tmpdir and not _is_android_sparse(path):
            size = _file_size(path)
            if size != None and size > 0:
                # Do not retry individual gzip chunks: the board tracks the
                # decompressed offset across chunks, so resending may append twice.
                status = _flash_gzip(run, part, path, size, level, limit, tmpdir, compressor)
                if status != 0:
                    return status
                continue
        RUYI.log.I(_msg("plugins/internal-device-provisioner-common/flash-to-partition").format(img_path=path, part=part))
        status = _run_with_retry(run, ["flash", part, path], retries)
        if status != 0:
            return status
    return 0


def _flash_selected(run, selected, sudo, retries=0):
    limit = None
    tmpdir = None
    compressor = "gzip"
    for _part, _path, level in selected:
        if level:
            if _is_usb_superspeed(sudo):
                RUYI.log.I(_m("gzip-superspeed"))
                break
            limit = _download_limit(sudo)
            if limit == None:
                RUYI.log.W(_m("gzip-unavailable"))
            else:
                tmpdir = _make_tmpdir()
                if tmpdir == None:
                    RUYI.log.W(_m("gzip-unavailable"))
                else:
                    compressor = _gzip_cmd()
            break
    status = _write(run, selected, limit, tmpdir, compressor=compressor, retries=retries)
    if tmpdir != None:
        _run(["rm", "-f", "-r", tmpdir])
    return status


def _run_fastboot_yaml(actions, yaml_path, paths, run, sudo, initial_brom):
    temp = {}
    vars_map = {}
    table_dir = yaml_path.rsplit("/", 1)[0] if "/" in yaml_path else ""
    all_candidates = list(paths.values())
    used_initial_brom = False
    last_stage_failed = False

    for action in actions:
        if _eval_skip_when(action.get("skip_when", ""), temp, vars_map):
            continue
        kind = action["type"]
        retries = action.get("retry", 0)
        skip_fail = action.get("skip_fail", False)

        if kind == "getvar":
            name = action.get("args", "")
            if not used_initial_brom and name == "version-brom":
                used_initial_brom = True
                val = initial_brom
            else:
                val = None
                for attempt in range(retries + 1):
                    val = _getvar(name, sudo)
                    if val:
                        break
                    if val == "" and retries == 0:
                        break
                    if attempt < retries:
                        RUYI.sleep(1.0)
            if val == None:
                if skip_fail:
                    val = ""
                else:
                    RUYI.log.F(_m("layout-probe-failed").format(variable=name))
                    return 1
            if "set" in action:
                temp[action["set"]] = val
            if "set_var" in action:
                vars_map[action["set_var"]] = val
        elif kind == "stage":
            file_arg = action.get("file", "")
            file_path = _resolve_recipe_file(file_arg, yaml_path, paths)
            if skip_fail and _file_size(file_path) == None:
                RUYI.log.W(_m("action-skip-failed").format(step="stage " + file_arg))
                last_stage_failed = True
                continue
            RUYI.log.I(_m("stage").format(path=file_path))
            status = _run_with_retry(run, ["stage", file_path], retries)
            if status != 0:
                last_stage_failed = True
                if skip_fail:
                    RUYI.log.W(_m("action-skip-failed").format(step="stage " + file_arg))
                    continue
                return status
            last_stage_failed = False
        elif kind == "continue":
            status = _run_with_retry(run, ["continue"], retries)
            if status == 0:
                RUYI.sleep(1.0)
            elif skip_fail:
                RUYI.log.W(_m("action-skip-failed").format(step="continue"))
            else:
                return status
        elif kind == "oem":
            arg = action.get("args", "")
            if arg == "ec:flash" and last_stage_failed:
                continue
            status = _run_with_retry(run, ["oem", arg], retries)
            if status != 0:
                if skip_fail:
                    if arg == "speed:super-speed":
                        RUYI.log.W(_msg("plugins/ruyi-device-provision-strategy-spacemit-k3/oem-speed-failed"))
                    else:
                        RUYI.log.W(_m("action-skip-failed").format(step="oem " + arg))
                else:
                    return status
        elif kind == "multi_flash":
            selected = []
            seen_tables = []
            for tpl in action.get("relate_partition", []):
                open_idx = tpl.find("{")
                close_idx = tpl.find("}")
                if open_idx >= 0 and close_idx > open_idx:
                    var = tpl[open_idx + 1:close_idx]
                    val = vars_map.get(var, "")
                    if not val or "NULL" in val.upper():
                        continue
                    prefix = tpl[:open_idx]
                    suffix = tpl[close_idx + 1:]
                    table_path = _select_table(all_candidates, val, prefix=prefix, suffix=suffix, table_dir=table_dir)
                    if table_path == None:
                        RUYI.log.W(_m("layout-mismatch").format(table=tpl, variable=var, size=val))
                        continue
                else:
                    table_path = _resolve_recipe_file(tpl, yaml_path, paths)
                    if _file_size(table_path) == None:
                        RUYI.log.W(_m("layout-mismatch").format(table=tpl, variable="file", size=tpl))
                        continue
                if table_path in seen_tables:
                    continue
                seen_tables.append(table_path)
                parsed = _read_table_writes("", table_path)
                if parsed != None:
                    selected.extend(parsed)
            if not selected:
                RUYI.log.F(_m("no-layout"))
                return 1
            status = _flash_selected(run, selected, sudo, retries=retries)
            if status != 0:
                return status
    return 0


def strategy(layouts, superspeed=False, fallback=None):
    supported = (
        hasattr(RUYI, "has_feature")
        and RUYI.has_feature("call-subprocess-v1")
        and RUYI.has_feature("call-subprocess-capture-v1")
    )
    if not supported and fallback != None:
        def fallback_flash(paths, blkdevs):
            RUYI.log.W(_m("legacy-fallback"))
            return fallback["flash_fn"](paths, blkdevs)

        return {
            "priority": fallback["priority"],
            "need_host_blkdevs_fn": fallback["need_host_blkdevs_fn"],
            "need_cmd": fallback["need_cmd"],
            "pretend_fn": fallback["pretend_fn"],
            "flash_fn": fallback_flash,
        }

    def pretend(paths, blkdevs):
        if not supported:
            return [_m("capture-required")]
        uboot_stage = paths["uboot_stage"] if "uboot_stage" in paths else paths["uboot"]
        steps = [_m("boot").format(fsbl=paths["fsbl"], uboot=uboot_stage)]
        if superspeed:
            steps.append(_m("speed"))
        msg = _msg("plugins/internal-device-provisioner-common/pretend-flash-to-partition")
        for variable, writes in layouts(paths):
            table = writes[0][0]
            candidates = _table_candidates(paths, table)
            steps.append(_m("layout").format(path=", ".join(candidates or [writes[0][1]])))
            steps.extend([msg.format(img_path=path, part=part) for part, path in writes])
        return steps

    def flash(paths, blkdevs):
        if not supported:
            RUYI.log.F(_m("capture-required"))
            return 1

        sudo = False
        brom = _getvar("version-brom", sudo)
        if brom == None:
            RUYI.log.W(_m("probe-failed"))
            if not RUYI.cli_ask_for_yesno_confirmation(_msg("plugins/internal-device-provisioner-common/prompt-retry-sudo")):
                return 1
            sudo = True
            brom = _getvar("version-brom", sudo)
            if brom == None:
                RUYI.log.F(_m("probe-failed"))
                return 1

        def run(*args):
            prefix = ["sudo", "fastboot"] if sudo else ["fastboot"]
            return RUYI.call_subprocess_argv(prefix + list(args))

        yaml_path = paths.get("fastboot_yaml")
        if yaml_path == None and "gpt" in paths:
            yaml_path = _resolve_image_path(paths["gpt"], "fastboot.yaml")
        if yaml_path != None:
            yaml_status, yaml_text = _capture(["cat", yaml_path])
            if yaml_status == 0:
                actions = _parse_fastboot_yaml(yaml_text)
                if actions:
                    return _run_fastboot_yaml(actions, yaml_path, paths, run, sudo, brom)

        if brom:
            status = _stage(run, paths["fsbl"])
            if status != 0:
                return status
            if superspeed:
                for attempt in range(4):
                    if _getvar("version", sudo):
                        break
                    if attempt < 3:
                        RUYI.sleep(1.0)
                if run("oem", "speed:super-speed") != 0:
                    RUYI.log.W(_msg("plugins/ruyi-device-provision-strategy-spacemit-k3/oem-speed-failed"))
            uboot_stage = paths["uboot_stage"] if "uboot_stage" in paths else paths["uboot"]
            status = _stage(run, uboot_stage, retries=3)
            if status != 0:
                return status

        if "ec" in paths:
            ec_path = paths["ec"]
            if _file_size(ec_path) != None:
                RUYI.log.I(_m("stage").format(path=ec_path))
                if _run_with_retry(run, ["stage", ec_path], 3) == 0:
                    if run("oem", "ec:flash") != 0:
                        RUYI.log.W(_m("action-skip-failed").format(step="oem ec:flash"))
                else:
                    RUYI.log.W(_m("action-skip-failed").format(step="stage " + ec_path))

        selected = []
        seen_tables = []
        for variable, writes in layouts(paths):
            size = _getvar(variable, sudo)
            if size == None:
                RUYI.log.F(_m("layout-probe-failed").format(variable=variable))
                return 1
            # The vendor recipe ignores a failed capacity query or NULL value,
            # so a board without that storage simply skips the layout.
            if not size or "NULL" in size.upper():
                continue
            table = writes[0][0]
            candidates = _table_candidates(paths, table) or [writes[0][1]]
            table_dir = candidates[0].rsplit("/", 1)[0] if "/" in candidates[0] else ""
            table_path = _select_table(candidates, size, table_dir=table_dir)
            if table_path == None:
                RUYI.log.W(_m("layout-mismatch").format(table=table, variable=variable, size=size))
                continue
            if table_path in seen_tables:
                continue
            seen_tables.append(table_path)
            parsed = _read_table_writes(table, table_path)
            if parsed != None:
                selected.extend(parsed)
            else:
                selected.extend([(part, path, 0) for part, path in writes])
        if not selected:
            RUYI.log.F(_m("no-layout"))
            return 1

        return _flash_selected(run, selected, sudo, retries=3)

    return {
        "priority": 10,
        "need_host_blkdevs_fn": _no_blkdevs,
        "need_cmd": ["sudo", "fastboot", "sh", "cat", "dd", "gzip", "od", "wc", "mktemp", "rm"],
        "pretend_fn": pretend,
        "flash_fn": flash,
    }

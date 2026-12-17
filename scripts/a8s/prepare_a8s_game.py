"""Stage supported GX B games and original audio for the A8S author SDK."""
import argparse
from base64 import b64decode
from hashlib import sha256
import json
from pathlib import Path
import struct
import subprocess


def integer(data, offset):
    return struct.unpack_from("<I", data, offset)[0]


def words(data, offset, count):
    return struct.unpack_from(f"<{count}I", data, offset)


def recognized_slots(source, report, manifest):
    if report["status"] != "static_candidates":
        raise ValueError("游戏入口尚未得到明确识别：" + str(report["issues"]))
    index = report.get("gameDirectoryOffset", manifest.get("gameDirectoryOffset"))
    limit = report.get("mediaTableOffset", manifest.get("mediaTableOffset"))
    if not (isinstance(index, int) and isinstance(limit, int) and 0x200 <= index < limit <= len(source)):
        raise ValueError("检查器未返回经过验证的游戏目录和媒体表位置。")
    first_group = integer(source, index)
    if not index < first_group < limit or (first_group - index) % 4:
        raise ValueError("游戏目录越界。")
    starts = words(source, index, (first_group-index)//4) + (limit,)
    if any(end - start < 72 for start, end in zip(starts, starts[1:])):
        raise ValueError("游戏目录边界重复或乱序。")
    playable = {slot["index"]: slot for slot in report["slots"]}
    result = []
    for slot, (start, end) in enumerate(zip(starts, starts[1:])):
        header = words(source, start, 18)
        kind, count, per_round, strategy, opening, ending = header[:6]
        if kind != 30:
            raise ValueError(f"题组 {slot + 1} 的类型 {kind} 未经验证。")
        if count == 0:
            continue
        entry = playable.get(slot)
        if entry is None or entry["questions"] != count or count > (end-start-72)//96:
            raise ValueError(f"题组 {slot + 1} 的题数与目录不匹配。")
        candidates = entry["entries"]
        entry_codes = sorted({candidate["oid"] for candidate in candidates})
        if not entry_codes or any(candidate.get("activeBookIDs") for candidate in candidates):
            raise ValueError(f"题组 {slot + 1} 的入口取决于选书状态，需要复核。")
        vectors = [pos for pos in range(start+72, end-4*count, 4)
                   if integer(source, pos) == pos+4*count]
        if len(vectors) != 1:
            raise ValueError(f"题组 {slot + 1} 的题目指针不明确。")
        vector = vectors[0]
        offsets = words(source, vector, count) + (end,)
        questions = []
        for position, boundary in zip(offsets, offsets[1:]):
            if position < vector + count*4 or position + 92 > boundary or (boundary-position) % 4:
                raise ValueError(f"题组 {slot + 1} 有越界题目。")
            question_header = words(source, position, 12)
            selector, prompt = question_header[:2]
            retries = question_header[5]
            position += 48
            lists = []
            for _ in range(11):
                if position + 4 > boundary:
                    raise ValueError(f"题组 {slot + 1} 的答案表被截断。")
                length = integer(source, position)
                position += 4
                if length > (boundary-position)//4:
                    raise ValueError(f"题组 {slot + 1} 的答案表越界。")
                lists.append(words(source, position, length))
                position += 4*length
            if position != boundary and (position + 4 != boundary or integer(source, position)):
                raise ValueError(f"题组 {slot + 1} 有无法解释的题目尾部字段。")
            prompts, correct, nearby, direct_success, _, hints, errors, success, failure, _, _ = lists
            right = [track for track in (*direct_success, *success) if track != 65535]
            if (not correct or not right or not errors or not failure or retries < 1 or
                    len(nearby) != len(hints) or set(correct) & set(nearby)):
                raise ValueError(f"题组 {slot + 1} 的答题反馈结构未获验证。")
            questions.append(dict(selector=selector, prompt=prompt, promptVariants=prompts,
                                  correct=correct, nearby=nearby, hints=hints, success=right,
                                  errors=errors, failure=failure, retries=retries,
                                  sourceHeader=question_header, sourceLists=lists))
        selectors = [question["selector"] for question in questions if question["selector"]]
        if selectors and (len(selectors) != count or len(set(selectors)) != count):
            raise ValueError(f"题组 {slot + 1} 具有无法无歧义转换的选题点。")
        if strategy not in (0, 1) or bool(selectors) != (strategy == 0) or not 0 < per_round <= count:
            raise ValueError(f"题组 {slot + 1} 的选题方式未获验证。")
        result.append(dict(index=slot, entryOIDs=entry_codes, entryEvidence=candidates,
                           perRound=per_round, opening=opening, ending=ending,
                           questionMode="select" if selectors else "random",
                           sourceHeader=header, extendedHeader=words(source, start+72, (vector-start-72)//4),
                           questions=questions))
    if not result or len(result) != len(playable):
        raise ValueError("源书不存在可转换的游戏题组。")
    return result


def tsv(path, lines):
    path.write_bytes(("\r\n".join(lines) + "\r\n").encode("utf-8"))


def stage(args):
    source = args.source.resolve()
    destination = args.stage.resolve()
    destination.mkdir(parents=True, exist_ok=True)
    if any(destination.iterdir()):
        raise ValueError("请提供空的制包临时目录。")
    cli = args.penconvert.resolve()
    inspection = json.loads(subprocess.check_output([cli, "inspect", source]))
    game_report = inspection.get("gameEntries")
    if not game_report or game_report["status"] != "static_candidates":
        raise ValueError("源文件没有已识别的 GX B 类型 30 游戏入口。")
    audio = destination / "audio"
    subprocess.run([cli, "extract-a8s-source", source, audio], check=True, stdout=subprocess.PIPE)
    manifest = json.loads((audio / "manifest.json").read_text())
    data = source.read_bytes()
    if sha256(data).hexdigest() != manifest["sourceSHA256"]:
        raise ValueError("源书和已提取音频的 SHA-256 不匹配。")
    groups = recognized_slots(data, game_report, manifest)

    routes = {route["code"]: route["mediaIDs"] for route in manifest["routes"] if route["mediaIDs"]}
    interactive = {oid for group in groups for oid in group["entryOIDs"]}
    for group in groups:
        for question in group["questions"]:
            interactive.update((*question["correct"], *question["nearby"], question["selector"]))
    cover = args.cover
    if cover is None:
        cover = next((oid for oid in sorted(routes) if oid not in interactive), None)
    if cover not in routes or cover in {oid for group in groups for oid in group["entryOIDs"]}:
        raise ValueError("未找到可用的开书点读码。请提供已知原书点位。")

    media = {item["media"]["id"]: item for item in manifest["media"]}
    checked_media = {}

    def track(id):
        if id not in checked_media:
            item = media.get(id)
            if not item or not item.get("mp3Frames"):
                raise ValueError(f"媒体 {id} 无法完整解码为 MP3。")
            filename = item["filename"]
            if Path(filename).name != filename or not filename.isascii():
                raise ValueError(f"媒体 {id} 文件名超出 SDK 支持范围。")
            if sha256((audio / filename).read_bytes()).hexdigest() != item["sha256"]:
                raise ValueError(f"媒体 {id} 的 SHA-256 与清单不符。")
            checked_media[id] = filename
        return checked_media[id]

    quiet = audio / "quiet.mp3"
    if args.ffmpeg:
        subprocess.run([args.ffmpeg, "-v", "error", "-f", "lavfi", "-i", "anullsrc=r=44100:cl=mono",
                        "-t", "0.04", "-codec:a", "libmp3lame", "-b:a", "64k", "-write_xing", "0",
                        "-id3v2_version", "0", str(quiet)], check=True)
    else:
        quiet.write_bytes(b64decode(SILENCE))

    actions = {}
    rows = [HEADER, "###V5"]
    intro_codes = {oid for group in groups for oid in group["entryOIDs"]}
    qids = 90000000
    for group in groups:
        body = group["questions"]
        selector_mode = group["questionMode"] == "select"
        for entry in group["entryOIDs"]:
            if entry in actions:
                raise ValueError(f"游戏入口 {entry} 被多个题组共用，无法在一个 A8S 包内分派。")
            actions[entry] = group["index"]
            for offset, question in enumerate(body):
                missing = set((*question["correct"], *question["nearby"])) - routes.keys()
                if missing or entry in question["correct"] or entry in question["nearby"]:
                    raise ValueError(f"SDK 答题点与普通点读目录冲突：{sorted(missing) or entry}")
                row = [""] * 54
                if offset == 0:
                    opening, ending = track(group["opening"]), track(group["ending"])
                    error = track(question["errors"][0])
                    select_again = track(group["extendedHeader"][0]) if selector_mode and group["extendedHeader"] else error
                    header = {0: entry, 1: f"Game {group['index']+1}", 4: 1, 5: 1, 6: 1,
                              7: 2 if selector_mode else 1, 8: len(body), 9: 0 if selector_mode else 2,
                              10: group["perRound"], 11: 0, 12: 30, 13: 2, 14: 0,
                              15: opening, 16: ending, 17: error, 18: ending, 19: ending, 20: ending,
                              21: select_again, 22: 0}
                    for key, value in header.items():
                        row[key] = str(value)
                while qids in routes or qids in interactive:
                    qids += 1
                fields = {30: question["selector"] if selector_mode else qids,
                          31: 1, 32: question["retries"], 33: 0, 34: track(question["prompt"]),
                          35: 0, 37: track(question["success"][0]), 38: track(question["failure"][0]),
                          39: track(question["errors"][0]), 41: 1, 42: track(question["success"][0]),
                          43: 0, 45: 1, 46: "|".join(map(str, question["correct"])),
                          47: ";".join("quiet.mp3" for _ in question["correct"]),
                          48: ";".join(track(question["errors"][0]) for _ in question["correct"]),
                          49: 0 if question["nearby"] else "", 50: "|".join(map(str, question["nearby"])),
                          51: ";".join(track(id) for id in question["hints"])}
                qids += 1
                for key, value in fields.items():
                    row[key] = str(value)
                rows.append("\t".join(row))
    ordinary = ["###V4-2021123"]
    for code, ids in sorted(routes.items()):
        if code in intro_codes:
            continue
        ordinary.append(f"{code}\t{7 if code == cover else 1}\t1\t\t\t" + "|".join(map(track, ids)))
    tsv(destination / "games.tsv", rows)
    tsv(destination / "oids.tsv", ordinary)
    product = dict(cover=cover, sourceSHA256=manifest["sourceSHA256"], groups=groups, stagedEntries=actions,
                   unstagedSlots=[], routes=routes,
                   audio={str(id): dict(file=value, sha256=media[id]["sha256"])
                          for id, value in checked_media.items()},
                   warnings=["自动开书码选自原书可点读且不参与答题的点位，实体位置及笔上选书需实测。",
                             "通用错误提示采用首题错误音。未移植原语言模式和 SDK 无对应字段的游戏参数。"])
    (destination / "game-source.json").write_text(json.dumps(product, ensure_ascii=False, indent=2)+"\n")
    print(json.dumps({"cover": cover, "stagedEntries": actions, "unstagedSlots": []}))


# Three silent MP3 frames fill the SDK-required per-answer sound field.
SILENCE = """
//tQxAADwAABpAAAACAAADSAAAAETEFNRTQuMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV
VVVVVVVVVVVVVVVVVVVVVUxBTUU0LjBVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV
VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV
VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVf/7UsRdg8AAAaQAAAAgAAA0gAAA
BFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV
VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV
VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV
VVVVVVVVVVVVVVVVVVVVVVVV//tSxKGDwAABpAAAACAAADSAAAAEVVVVVVVVVVVVVVVVVVVVVVVV
VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV
VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV
VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVU=
"""

HEADER = "\t".join("游戏进入码|游戏描述|点读码显示资源类型|点读码显示资源|场景数量|场景序号|游戏类型|游戏子类型|游戏问题个数|提问模式|退出游戏问题个数|问题回答错误是否退出|游戏单次超时时间|超时多少次退出游戏|答对问题退出是否记住当前问题号|进入游戏提示音列表|超时退出游戏提示音列表|通用错误提示音列表|成功回答所有问题退出游戏提示音列表|答题失败（一题都没有答对）退出游戏提示音列表|部分正确退出游戏提示音列表|不在问题状态下，点非提问码提示音（仅点码提问有效）|错误答案是否先播放通用错误提示音|游戏背景音列表|游戏退出后播放一段音频|挑战游戏结束退出时间|挑战游戏结束提示音|挑战游戏成绩分段|挑战游戏成绩提示音||问题点读码|答对多少个答案退出问题|失败多少次退出问题|点到特殊错误码，是否重新播放问题|问题提示音列表|多轮提示音播放顺序|多轮提问提示音列表|答题成功提示音列表|答题失败提示音列表|超时提示音列表|重复答案提示音|随机播放赞美声策略|赞美声列表|超时是否优先播放答案提示音||答案点读码规则|答案点读码列表|正确答案提示音列表|答案提示音列表|特殊错误答案提示音播放规则|特殊错误点读码列表|特殊答案点读码提示音列表|问题进行码|问题进行码音频列表".split("|"))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("stage", type=Path)
    parser.add_argument("--penconvert", type=Path, required=True)
    parser.add_argument("--ffmpeg", help="Generate an alternate silent fixture instead of the included MP3")
    parser.add_argument("--cover", type=int)
    try:
        stage(parser.parse_args())
    except (ValueError, KeyError, OSError, struct.error, subprocess.CalledProcessError) as error:
        parser.exit(1, f"{error}\n")

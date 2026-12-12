// File-name parsing tests. Run: App/Tests/run.sh
// Paths are "/"-separated; only the last levels count (file name + one or two folders up).

import Foundation

struct Case {
    let path: String
    let expect: ParsedName
}

func movie(_ title: String, _ year: Int?) -> ParsedName {
    ParsedName(kind: .movie, title: title, year: year)
}
func episode(_ show: String, _ s: Int, _ e: Int, year: Int? = nil, endEpisode: Int? = nil) -> ParsedName {
    ParsedName(kind: .episode, title: show, year: year, season: s, episode: e, endEpisode: endEpisode)
}

let cases: [Case] = [
    // Films: dot-separated scene naming
    Case(path: "/Movies/The.Matrix.1999.2160p.UHD.BluRay.x265.10bit.DV.HDR-GROUP.mkv", expect: movie("The Matrix", 1999)),
    Case(path: "/Movies/Blade.Runner.2049.2017.1080p.BluRay.x264.mkv", expect: movie("Blade Runner 2049", 2017)),
    Case(path: "/Movies/2001.A.Space.Odyssey.1968.REMASTERED.mkv", expect: movie("2001 A Space Odyssey", 1968)),
    Case(path: "/Movies/Dune Part Two (2024) [2160p] [DV].mkv", expect: movie("Dune Part Two", 2024)),
    Case(path: "/Movies/1917.2019.1080p.mkv", expect: movie("1917", 2019)),
    Case(path: "/Movies/Inception_2010_BluRay.mp4", expect: movie("Inception", 2010)),
    // Films: year in the folder, messy file name
    Case(path: "/Movies/Interstellar (2014)/movie.mkv", expect: movie("Interstellar", 2014)),
    Case(path: "/Movies/Oppenheimer (2023)/Oppenheimer.2023.2160p.mkv", expect: movie("Oppenheimer", 2023)),
    // Chinese
    Case(path: "/电影/流浪地球2.The.Wandering.Earth.II.2023.2160p.WEB-DL.H265.DV.mkv", expect: movie("流浪地球2 The Wandering Earth II", 2023)),
    Case(path: "/电影/[霸王别姬].Farewell.My.Concubine.1993.BluRay.mkv", expect: movie("霸王别姬 Farewell My Concubine", 1993)),
    Case(path: "/电影/让子弹飞 (2010).mkv", expect: movie("让子弹飞", 2010)),
    Case(path: "/电影/无名之辈.mkv", expect: movie("无名之辈", nil)),
    // Episodes: SxxEyy
    Case(path: "/TV/Breaking.Bad.S01E02.Cats.in.the.Bag.1080p.mkv", expect: episode("Breaking Bad", 1, 2)),
    Case(path: "/TV/The.Last.of.Us.S01E09.2160p.DV.mkv", expect: episode("The Last of Us", 1, 9)),
    Case(path: "/TV/Doctor.Who.2005.S03E10.mkv", expect: episode("Doctor Who", 3, 10, year: 2005)),
    Case(path: "/TV/Show.Name.S02E01E02.mkv", expect: episode("Show Name", 2, 1, endEpisode: 2)),
    Case(path: "/TV/show name s1e5.mp4", expect: episode("show name", 1, 5)),
    Case(path: "/TV/Friends - 1x03 - The One with the Thumb.avi", expect: episode("Friends", 1, 3)),
    // Episodes: name only in the folder
    Case(path: "/TV/Severance/Season 2/S02E03.mkv", expect: episode("Severance", 2, 3)),
    Case(path: "/TV/Severance/Season 01/Episode 4.mkv", expect: episode("Severance", 1, 4)),
    Case(path: "/TV/Fargo/S01/E05.mkv", expect: episode("Fargo", 1, 5)),
    Case(path: "/TV/Dark (2017)/Season 1/Dark.S01E01.mkv", expect: episode("Dark", 1, 1, year: 2017)),
    // Chinese episodes
    Case(path: "/剧集/漫长的季节/漫长的季节.第03集.4K.mp4", expect: episode("漫长的季节", 1, 3)),
    Case(path: "/剧集/权力的游戏 第一季/权力的游戏 第一季 第5集.mkv", expect: episode("权力的游戏", 1, 5)),
    Case(path: "/剧集/三体/三体.S01E12.2023.2160p.mkv", expect: episode("三体", 1, 12)),
    Case(path: "/剧集/繁花/第二季/EP07.mkv", expect: episode("繁花", 2, 7)),
    // Anime (fansub groups)
    Case(path: "/Anime/[SubsPlease] Frieren - 03 (1080p) [ABCD1234].mkv", expect: episode("Frieren", 1, 3)),
    Case(path: "/Anime/[Nekomoe kissaten][Bocchi the Rock!][05][1080p][CHS].mp4", expect: episode("Bocchi the Rock!", 1, 5)),
]

// To be skipped (samples, extras)
let skipped = [
    "/Movies/The.Matrix.1999/Sample/sample-the.matrix.mkv",
    "/Movies/Inception (2010)/Extras/Making Of.mkv",
    "/Movies/Inception (2010)/Featurettes/Behind.mkv",
    "/Movies/foo-sample.mkv",
]

var failed = 0
// Blu-ray disc folders (parsed with folder: true; the name has no extension)
let discCases: [Case] = [
    Case(path: "/Movies/Avatar.2009.UHD.BluRay.2160p", expect: movie("Avatar", 2009)),
    Case(path: "/Movies/Blade Runner 2049 (2017)", expect: movie("Blade Runner 2049", 2017)),
    Case(path: "/Movies/Avatar (2009)/AVATAR_DISC1", expect: movie("Avatar", 2009)),
]
for c in discCases {
    let got = NameParser.parse(path: c.path, folder: true)
    if got != c.expect {
        failed += 1
        print("FAIL \(c.path) (disc)\n   want \(c.expect)\n   got  \(String(describing: got))")
    }
}

for c in cases {
    let got = NameParser.parse(path: c.path)
    if got != c.expect {
        failed += 1
        print("FAIL \(c.path)\n   想要 \(c.expect)\n   得到 \(String(describing: got))")
    }
}
for p in skipped where !NameParser.isExtra(path: p) {
    failed += 1
    print("FAIL 应跳过: \(p)")
}
print(failed == 0 ? "全部通过 (\(cases.count + discCases.count + skipped.count))" : "\(failed) 个失败")
exit(failed == 0 ? 0 : 1)

import Foundation
import MeMusicCore

/// Being on air (`/v1/social/air…`): someone's phone says what it plays and where it is in it, and whoever listens along
/// plays their own copy at the same place. In a jam they put songs on too: the queue is the host's phone's, and what
/// others want done with it waits here until that phone has done it. Only in memory: a restart takes everyone off, and
/// nothing of it is kept.
actor Air {
    private struct Station {
        var state: AirState
        /// When the state was true, by this server's clock.
        var at: Double
        var version: Int
        /// Who's listening, and when each last asked.
        var listeners: [String: Double] = [:]
        /// Who went their own way and may come back, and when each last looked.
        var aside: [String: Double] = [:]
        /// A jam: what the host's phone hasn't done yet, and whom it was last told are in, and out of step.
        var asks: [JamDesk.Ask] = []
        var told: [[String]]?
        /// A jam: what was sent in the last few seconds, when, and the last one the host's phone has been told of.
        var reactions: [(sent: JamReaction, at: Double)] = []
        var seen = 0
    }

    /// How long a listener's question waits for something to change, and how long they count after their last one.
    static let patience: Double = 25
    static let gone: Double = 40
    /// How soon somebody who has been answered asks again, at the latest: a phone on a bad line needs a moment.
    static let back: Double = 15
    /// How long somebody who's out of step counts as in the jam after they last looked: twice what a phone in a pocket takes.
    static let away: Double = 60
    /// A jam whose host has paused and locked their phone isn't over: it says nothing until they go on.
    static let paused: Double = 300

    private let social: Social
    private let catalog: Catalog
    private let lending: Lending
    private let now: @Sendable () -> Double
    private var stations: [String: Station] = [:]
    /// Counted from the time, so a phone that asks after one from before a restart isn't told it's still the same.
    private var versions = Int(Date().timeIntervalSince1970)
    private var news: [String: Int] = [:]
    private var waiting: [String: [UUID: CheckedContinuation<Void, Never>]] = [:]

    /// The version of somebody's news before there was any.
    private let quiet = Int(Date().timeIntervalSince1970)

    /// Until when who's on air isn't known: this has only just started, and their phones have yet to say so again.
    private let settled: Double

    init(social: Social, catalog: Catalog, lending: Lending, settling: Double = 0, now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }) {
        self.social = social
        self.catalog = catalog
        self.lending = lending
        self.now = now
        settled = now() + settling
    }

    private func station(_ name: String) -> Station? {
        stations[name].flatMap { now() - $0.at < ($0.state.jam != nil && !$0.state.playing ? Self.paused : AirState.heartbeat * 3) ? $0 : nil }
    }

    /// What of it somebody may know. Not asked into the jam, there is none: the host is on air like any other time, or, when
    /// it's only for the jam, not at all.
    private func station(_ name: String, for user: String) -> Station? {
        guard var there = station(name), let jam = there.state.jam, let with = jam.with, user != name, !with.contains(user) else { return station(name) }
        guard jam.open == true else { return nil }
        there.state.jam = nil
        there.state.queue = there.state.queue?.map { AirRow(id: $0.id, song: $0.song) }
        return there
    }

    /// Whether they're on air, and with which jam, for somebody who sees them. Asked in again, it's as good as another jam:
    /// their phone says so once for each.
    func standing(_ name: String, for user: String) -> (on: Bool, jam: String?) {
        let there = station(name, for: user), jam = there?.state.jam
        return (there != nil, jam.map { jam in jam.again?[user].map { "\(jam.id)/\($0)" } ?? jam.id })
    }

    /// Whether these two are hearing the same thing, or are asked to: then songs go from one to the other.
    func together(_ a: String, _ b: String) -> Bool { hears(b, a) || hears(a, b) }

    private func hears(_ name: String, _ host: String) -> Bool {
        guard let there = station(host, for: name) else { return false }
        return there.listeners[name].map { now() - $0 < Self.gone } ?? false || there.state.jam?.with?.contains(name) == true
    }

    /// What a song from one of them is for, when it's only for hearing it together: on whose air, and in which jam.
    func hearing(_ name: String, with other: String) -> Hearing? {
        guard let host = [other, name].first(where: { hears($0 == name ? other : name, $0) }) ?? [other, name].first(where: { station($0) != nil }) else { return nil }
        return Hearing(host: host, jam: station(host, for: name)?.state.jam?.id)
    }

    /// Everything somebody is in now: on air themselves, listening to somebody, or asked into a jam that's on. Songs that are only
    /// for that stay. Each both with and without its jam, for a song from before that began.
    func hearing(_ name: String) -> Set<Hearing> {
        var all = Set<Hearing>()
        for host in stations.keys where host == name ? station(name) != nil : hears(name, host) {
            all.insert(Hearing(host: host))
            all.insert(Hearing(host: host, jam: station(host, for: name)?.state.jam?.id))
        }
        return all
    }

    /// These people can play something they couldn't: whoever they listen to is told anew.
    func heard(more people: [String]) {
        for (host, there) in stations where people.contains(where: { there.listeners[$0] != nil }) {
            versions += 1
            stations[host]?.version = versions
            wake(host)
        }
    }

    /// `PUT /v1/social/air`. Answers with who's listening.
    func tell(_ state: AirState, from user: String) async throws -> [String] {
        let circle = await social.circle(of: user)
        guard circle.isIn, circle.settings[user]?.paused != true else { throw Refusal(.forbidden, "You can't be on air in a private session, or without Friends.") }
        var state = state
        state.song = state.song.flatMap(Together.clean)
        state.queue = (state.queue ?? []).prefix(AirState.ahead).compactMap { row in
            Together.clean(row.song).map { AirRow(id: String(row.id.prefix(40)), song: $0, by: row.by.map { String($0.prefix(60)) }) }
        }
        if let jam = state.jam {
            state.jam = AirJam(id: String(jam.id.prefix(40)), by: jam.by.map { String($0.prefix(60)) }, added: min(max(jam.added, 0), state.queue?.count ?? 0),
                               list: Social.line(jam.list, 100), with: jam.with.map { circle.others.intersection($0).sorted() }, open: jam.open,
                               on: jam.on.map { String($0.prefix(40)) }, steer: jam.steer, again: jam.again?.filter { circle.others.contains($0.key) },
                               did: jam.did.map { JamDid(number: $0.number, by: String($0.by.prefix(60)), what: String($0.what.prefix(10)), title: Social.line($0.title, 200)) })
        }
        state.position = min(max(state.position.isFinite ? state.position : 0, 0), 86400)
        let t = now(), old = station(user)
        // Where they'd be by now had nothing happened. Told again only to say they're still there: nothing's new.
        let same = old.map { $0.state.isSame(as: state) && abs(Self.place($0.state, $0.at, t) - state.position) < 1 } ?? false
        versions += 1
        var station = old ?? Station(state: state, at: t, version: versions)
        let new = state.jam != nil && old?.state.jam?.id != state.jam?.id
        if new { (station.asks, station.told, station.reactions) = ([], nil, []) }
        (station.state, station.at) = (state, t)
        if !same { station.version = versions }
        stations[user] = station
        if !same { wake(user) }
        // Those who are asked in, when they are.
        let asked = state.jam.map { $0.with.map(Set.init) ?? circle.others } ?? [], before = new ? [] : old?.state.jam.map { $0.with.map(Set.init) ?? circle.others } ?? []
        // And those who are asked again: they said no, or left.
        let again = asked.filter { state.jam?.again?[$0] ?? 0 > (new ? 0 : old?.state.jam?.again?[$0] ?? 0) }
        ring(asked.subtracting(before).union(again).sorted())
        return listeners(of: user, circle)
    }

    func off(_ user: String) {
        stations[user] = nil
        wake(user)
        wake(Self.desk(user))
    }

    private static func place(_ state: AirState, _ at: Double, _ t: Double) -> Double { state.position + (state.playing ? t - at : 0) }

    /// In a jam, those in it. For somebody who doesn't know there's one, everyone who's listening.
    private func listeners(of name: String, _ circle: Social.Circle) -> [String] {
        let with = station(name, for: circle.me)?.state.jam?.with
        return (stations[name]?.listeners ?? [:]).filter { circle.sees($0.key) && now() - $0.value < Self.gone && with?.contains($0.key) != false }.keys.sorted()
    }

    /// In a jam and out of step with it. Listening along without one, somebody who does something else has just gone.
    private func aside(of name: String, _ circle: Social.Circle) -> [String] {
        guard let jam = station(name, for: circle.me)?.state.jam else { return [] }
        return (stations[name]?.aside ?? [:]).filter { circle.sees($0.key) && now() - $0.value < Self.away && jam.with?.contains($0.key) != false }.keys.sorted()
    }

    /// Who's in has changed: everyone who's in hears of it, not only the host.
    private func changed(_ name: String) {
        versions += 1
        stations[name]?.version = versions
        wake(name)
        wake(Self.desk(name))
    }

    /// `GET /v1/social/air/{name}?after=`. `apart`: they were along and went their own way, and only want to know whether
    /// there's still something to come back to.
    func listen(to name: String, after version: Int?, apart: Bool = false, as user: String) async throws -> AirNow {
        func look() async throws -> (Social.Circle, Station) {
            let circle = await social.circle(of: user)
            guard circle.isIn, circle.others.contains(name) else { throw Refusal(.gone, "\(name) is off air.") }
            guard let station = station(name, for: user) else {
                throw now() < settled ? Refusal(.notYet, "The server has just started. One moment.") : Refusal(.gone, "\(name) is off air.")
            }
            return (circle, station)
        }
        var (circle, found) = try await look()
        if apart {
            if stations[name]?.aside.updateValue(now(), forKey: user) == nil {
                stations[name]?.listeners[user] = nil
                changed(name)
            }
            miss(user, from: name, after: Self.away)
        } else {
            let t = now(), last = stations[name]?.listeners.updateValue(t, forKey: user)
            if stations[name]?.aside.removeValue(forKey: user) != nil || last.map({ t - $0 >= Self.gone }) ?? true {
                changed(name)
                // What they're about to be told already has them in it.
                found.version = stations[name]?.version ?? found.version
            }
            miss(user, from: name, after: Self.gone)
        }
        if !apart, let version, version == found.version {
            await wait(for: name)
            (circle, found) = try await look()
            // Gone while this waited: they stay gone. Answered, an app that's still there asks again at once.
            if !apart, stations[name]?.listeners[user] != nil {
                stations[name]?.listeners[user] = now() - Self.gone + Self.back
                miss(user, from: name, after: Self.back)
            }
        }
        // Whose song it is, only if it's someone they know of.
        let seen = circle.others
        func known(_ by: String?) -> String? { by.flatMap { $0 == user || seen.contains($0) ? $0 : nil } }
        var song: FoundSong?, queue: [AirRow<FoundSong>] = [], jam = found.state.jam
        if let wanted = found.state.song {
            let rows = found.state.queue ?? [], all = await lending.marked(await catalog.found([wanted] + rows.map(\.song), for: await social.viewer(for: user), together: true), for: user)
            song = all.first
            queue = zip(rows, all.dropFirst()).map { AirRow(id: $0.id, song: $1, by: known($0.by)) }
        }
        let by = known(jam?.by), did = jam?.did.flatMap { known($0.by) == nil ? nil : $0 }
        jam?.by = by
        jam?.did = did
        jam?.with = nil
        jam?.open = nil
        jam?.again = nil
        return AirNow(version: found.version, song: song, playing: found.state.playing, position: Self.place(found.state, found.at, now()),
                      listeners: listeners(of: name, circle), aside: jam == nil ? nil : aside(of: name, circle), queue: queue, jam: jam,
                      reactions: jam == nil ? nil : reactions(to: name, circle))
    }

    /// `apart`: only out of step.
    func leave(_ name: String, _ user: String, apart: Bool = false) {
        guard stations[name] != nil else { return }
        let was = stations[name]?.listeners.removeValue(forKey: user) != nil, wasAside = stations[name]?.aside.removeValue(forKey: user) != nil
        if apart, was || wasAside {
            stations[name]?.aside[user] = now()
            miss(user, from: name, after: Self.away)
        }
        if was || wasAside && !apart { changed(name) }
    }

    // MARK: A jam

    private static func desk(_ host: String) -> String { "desk/" + host }

    /// Somebody's jam, for someone who may be in it.
    private func jam(of name: String, for user: String) async throws -> Social.Circle {
        let circle = await social.circle(of: user)
        guard circle.isIn, circle.sees(name), station(name, for: user)?.state.jam != nil else { throw Refusal(.gone, "\(name)'s jam is over.") }
        return circle
    }

    private func ask(_ host: String, _ ask: JamDesk.Ask) throws {
        guard (stations[host]?.asks.count ?? 0) < 200 else { throw Refusal(.tooMany, "\(host)'s iPhone can't keep up. Try again in a moment.") }
        versions += 1
        var ask = ask
        ask.number = versions
        stations[host]?.asks.append(ask)
        wake(Self.desk(host))
    }

    /// `POST /v1/social/air/{name}/songs`. The host's own are on their queue already: they only hear who misses out.
    func add(_ songs: [SongName], to name: String, by user: String) async throws -> JamAnswer {
        let circle = try await jam(of: name, for: user), songs = songs.prefix(JamAnswer.most).compactMap(Together.clean)
        guard !songs.isEmpty else { throw Refusal(.bad, "Which song?") }
        let theirs = await catalog.found(songs, for: await social.viewer(for: name), together: true)
        var missing = songs.indices.map { JamAnswer.Missing(title: songs[$0].title, who: theirs[$0].track == nil && name != user ? [name] : []) }
        for other in listeners(of: name, circle) where other != user && other != name {
            for (i, song) in await catalog.found(songs, for: await social.viewer(for: other), together: true).enumerated() where song.track == nil { missing[i].who.append(other) }
        }
        // Anything can have happened while that was looked up.
        _ = try await jam(of: name, for: user)
        let there = theirs.filter { $0.track != nil }
        if !there.isEmpty, name != user { try ask(name, .init(number: 0, by: user, add: there)) }
        return JamAnswer(missing: missing.filter { !$0.who.isEmpty })
    }

    /// `DELETE /v1/social/air/{name}/songs/{id}`. Whether it's theirs, the host's phone knows.
    func takeOut(_ id: String, of name: String, by user: String) async throws {
        _ = try await jam(of: name, for: user)
        try ask(name, .init(number: 0, by: user, takeOut: String(id.prefix(40))))
    }

    /// `POST /v1/social/air/{name}/moves`. What there is to do it to, the host's phone knows.
    func move(_ move: JamMove, of name: String, by user: String) async throws {
        _ = try await jam(of: name, for: user)
        guard name != user, let jam = stations[name]?.state.jam, jam.on != nil else { throw Refusal(.bad, "That can't be done to this jam.") }
        guard jam.steer == true else { throw Refusal(.forbidden, "Only \(name) controls the music.") }
        func id(_ text: String?) -> String? { text.map { String($0.prefix(40)) } }
        try ask(name, .init(number: 0, by: user, move: JamMove(on: id(move.on) ?? "", skip: move.skip, to: id(move.to), back: move.back, song: id(move.song), before: id(move.before))))
    }

    /// `POST /v1/social/air/{name}/reactions`, by whoever hears the jam, its host too.
    func react(_ what: String, to name: String, by user: String) async throws {
        _ = try await jam(of: name, for: user)
        guard JamReaction.all.contains(what) else { throw Refusal(.bad, "That can't be sent.") }
        guard var there = stations[name], name == user || there.listeners[user].map({ now() - $0 < Self.gone }) == true else { throw Refusal(.gone, "You're not in \(name)'s jam.") }
        let t = now()
        there.reactions.removeAll { t - $0.at > JamReaction.kept }
        guard there.reactions.count(where: { $0.sent.by == user }) < JamReaction.most else { throw Refusal(.tooMany, "One moment.") }
        // Told by `changed`, which counts one further.
        there.reactions.append((JamReaction(number: versions + 1, by: user, what: what), t))
        stations[name] = there
        changed(name)
    }

    /// What of them somebody may see: none by people they don't.
    private func reactions(to name: String, _ circle: Social.Circle) -> [JamReaction] {
        (stations[name]?.reactions ?? []).filter { now() - $0.at <= JamReaction.kept && $0.sent.by.map(circle.sees) == true }.map(\.sent)
    }

    /// Tells the others once somebody counts as gone, having not asked again by then: nobody says so when an app is closed.
    private func miss(_ user: String, from host: String, after seconds: Double) {
        Task {
            try? await Task.sleep(for: .seconds(seconds + 0.2))
            if let last = stations[host]?.listeners[user], now() - last >= Self.gone {
                stations[host]?.listeners[user] = nil
                changed(host)
            }
            if let last = stations[host]?.aside[user], now() - last >= Self.away {
                stations[host]?.aside[user] = nil
                changed(host)
            }
        }
    }

    /// `GET /v1/social/air?after=`, by the host.
    func desk(of user: String, after: Int?) async throws -> JamDesk {
        func look() async throws -> JamDesk {
            let circle = await social.circle(of: user)
            guard station(user)?.state.jam != nil else { throw Refusal(.gone, "You have no jam on.") }
            if let after { stations[user]?.asks.removeAll { $0.number <= after } }
            let asks = stations[user]?.asks ?? []
            return JamDesk(version: asks.last?.number ?? after ?? 0, asks: asks, listeners: listeners(of: user, circle), aside: aside(of: user, circle), reactions: reactions(to: user, circle))
        }
        var found = try await look()
        if after != nil, found.asks.isEmpty, [found.listeners, found.aside ?? []] == stations[user]?.told, found.reactions?.last?.number ?? 0 <= stations[user]?.seen ?? 0 {
            await wait(for: Self.desk(user))
            found = try await look()
        }
        stations[user]?.told = [found.listeners, found.aside ?? []]
        if let last = found.reactions?.last?.number { stations[user]?.seen = last }
        return found
    }

    // MARK: News

    /// Something for these people: a song, a mixtape, a jam.
    func ring(_ people: [String]) {
        for name in people {
            versions += 1
            news[name] = versions
            wake("news/" + name)
        }
    }

    /// `GET /v1/social/news?after=`, but for what's waiting. Someone nothing has happened to since the start is at `quiet`.
    func news(for user: String, after: Int?) async -> Int {
        if let after, after == news[user] ?? quiet { await wait(for: "news/" + user) }
        return news[user] ?? quiet
    }

    private func wait(for name: String) async {
        let id = UUID()
        let clock = Task {
            try? await Task.sleep(for: .seconds(Self.patience))
            self.wake(name, only: id)
        }
        await withCheckedContinuation { waiting[name, default: [:]][id] = $0 }
        clock.cancel()
    }

    private func wake(_ name: String, only: UUID? = nil) {
        if let only { waiting[name]?.removeValue(forKey: only)?.resume() } else { waiting.removeValue(forKey: name)?.values.forEach { $0.resume() } }
    }
}

/// What people's taste has in common (`/v1/social/taste`, `/v1/social/blend/{name}`). For each who shares it
/// (`SocialSettings.taste`), the songs their phone says they play most and how often, in data/taste.json; never when, and
/// gone the moment they stop sharing it.
actor Taste {
    private let social: Social
    private let catalog: Catalog
    private let now: @Sendable () -> Double
    private let store: JSONFile<[String: [TastePlay]]>
    private var plays: [String: [TastePlay]]

    init(config: ServerConfig, social: Social, catalog: Catalog, now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }) {
        self.social = social
        self.catalog = catalog
        self.now = now
        store = JSONFile(url: config.data.appending(path: "taste.json"))
        plays = store.load() ?? [:]
    }

    /// `PUT /v1/social/taste`: in place of the list before. Dropped without a word when they don't share it.
    func set(_ list: [TastePlay], for user: String) async {
        let circle = await social.circle(of: user)
        guard circle.isIn, circle.settings[user]?.taste == true else { return }
        plays[user] = list.compactMap { play in Together.clean(play.song).map { TastePlay(song: $0, plays: min(max(play.plays, 1), 100_000)) } }
            .sorted { $0.plays > $1.plays }.prefix(TastePlay.limit).map { $0 }
        store.save(plays)
    }

    func forget(_ user: String) {
        guard plays.removeValue(forKey: user) != nil else { return }
        store.save(plays)
    }

    /// `GET /v1/social/blend/{name}`.
    func blend(_ user: String, with name: String) async throws -> Blend {
        let circle = await social.circle(of: user)
        guard circle.isIn, circle.settings[user]?.taste == true, circle.others.contains(name), circle.settings[name]?.taste == true else {
            throw Refusal(.gone, "You two don't compare taste.")
        }
        let mine = plays[user] ?? [], theirs = plays[name] ?? []
        let both = Self.compare(mine, theirs)
        // The same songs for both of them all day, others tomorrow. Those of both first, then one each in turn.
        let day = Int(now() / 86400), seed = [user, name].sorted().joined(separator: "|") + "|\(day)"
        func today(_ list: [TastePlay]) -> [TastePlay] {
            list.sorted { Double($0.plays).squareRoot() * Self.chance(seed, $0.song) > Double($1.plays).squareRoot() * Self.chance(seed, $1.song) }
        }
        let had = Set(mine.map { Together.key($0.song) }), has = Set(theirs.map { Together.key($0.song) })
        let shared = today(mine.filter { has.contains(Together.key($0.song)) }).prefix(12)
        let one = today(mine.filter { !has.contains(Together.key($0.song)) }).prefix(40), other = today(theirs.filter { !had.contains(Together.key($0.song)) }).prefix(40)
        var mix: [(SongName, String?)] = shared.map { ($0.song, nil) }
        for i in 0 ..< max(one.count, other.count) {
            if i < one.count { mix.append((one[one.startIndex + i].song, user)) }
            if i < other.count { mix.append((other[other.startIndex + i].song, name)) }
        }
        let blind = theirs.filter { !had.contains(Together.key($0.song)) && $0.plays >= 3 }.prefix(10)
        let viewer = await social.viewer(for: user)
        let found = await catalog.found(mix.map(\.0), for: viewer), loves = await catalog.found(blind.map(\.song), for: viewer)
        let playable = zip(mix, found).filter { $1.track != nil }.prefix(30).map { Blend.Song(song: $1, by: $0.1) }
        // Shuffled into each other, the same way each time it's looked at today.
        return Blend(percent: both.percent, artists: both.artists, songs: playable.sorted { Self.chance(seed + "x", $0.song.name) < Self.chance(seed + "x", $1.song.name) }, blind: loves)
    }

    /// 0…1, the same for the same words: Hasher differs at every start.
    private static func chance(_ seed: String, _ song: SongName) -> Double {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in (seed + Together.key(song)).utf8 { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        hash ^= hash >> 33
        return Double((hash &* 0xff51_afd7_ed55_8ccd) >> 11) / Double(UInt64(1) << 53)
    }

    /// How alike two lists are, by whom they play: the angle between them, each artist counting by the root of its plays,
    /// so one song on repeat isn't all there is to somebody.
    static func compare(_ a: [TastePlay], _ b: [TastePlay]) -> (percent: Int, artists: [String]) {
        func artists(_ list: [TastePlay]) -> [String: (weight: Double, name: String)] {
            var sum: [String: (weight: Double, name: String)] = [:]
            for play in list {
                guard let artist = play.song.artist?.split(separator: ",").first.map(String.init) else { continue }
                sum[ServerPlaylists.key(artist), default: (0, artist)].weight += Double(play.plays)
            }
            return sum.mapValues { ($0.weight.squareRoot(), $0.name) }
        }
        let one = artists(a), other = artists(b)
        func length(_ v: [String: (weight: Double, name: String)]) -> Double { v.values.reduce(0) { $0 + $1.weight * $1.weight }.squareRoot() }
        let size = length(one) * length(other)
        guard size > 0 else { return (0, []) }
        let common = one.keys.filter { other[$0] != nil }.map { (name: one[$0]!.name, weight: one[$0]!.weight * other[$0]!.weight) }.sorted { ($1.weight, $0.name) < ($0.weight, $1.name) }
        // Two people who share anything are closer than the angle says: 0.25 of it already feels like half.
        let angle = common.reduce(0) { $0 + $1.weight } / size
        return (min(100, Int((angle.squareRoot() * 100).rounded())), common.prefix(8).map(\.name))
    }
}

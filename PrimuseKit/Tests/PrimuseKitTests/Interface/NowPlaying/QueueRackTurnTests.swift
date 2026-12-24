import Foundation
import Testing
@testable import PrimuseKit

@Suite("唱片架的手感")
struct QueueRackTurnTests {
    /// iPhone Duo 外屏弹出的队列：架子占左边一半多，翻一张只要拖四十几点。
    private static let duoSheet = QueueRackTurn(layout: .init(width: 212, height: 330, inSheet: true), count: 40)
    /// Duo 展开横握，播放页右边那一栏。
    private static let duoPane = QueueRackTurn(layout: .init(width: 400, height: 510), count: 40)
    /// 桌面半折的下半屏，最矮的一种。
    private static let tabletop = QueueRackTurn(layout: .init(width: 445, height: 250), count: 40)
    /// 普通手机弹出的队列拉到全屏。
    private static let phoneSheet = QueueRackTurn(layout: .init(width: 393, height: 740, inSheet: true), count: 40)
    private static let everywhere = [duoSheet, duoPane, tabletop, phoneSheet]

    /// 滚动视图要等手指挪过十点才起步，这十点不补。
    private static let slop = 10.0

    /// 从第 `index` 张起手拖 `travel` 点再松手，照着滚动视图报数的样子走一遍。返回途中架子每一步画在第几张，和松手后停在哪一张。
    private func drag(
        _ turn: QueueRackTurn, from index: Int, by travel: Double, releasing velocity: Double = 0
    ) -> (path: [Double], landed: Int?) {
        var grip = QueueRackGrip()
        let start = turn.rest(at: index).offset
        let sign = travel < 0 ? -1.0 : 1
        var offset = start
        var path: [Double] = []
        grip.press(at: offset)
        for step in 1...Int(abs(travel)) {
            let finger = Double(step) * sign
            if Double(step) <= Self.slop {
                _ = grip.pull(finger, at: offset, within: 0...turn.limit)
            } else {
                offset = start - (finger - Self.slop * sign)
                // 起步那一下补齐一次就够，之后和手指一直差不多一点。
                if Double(step) == Self.slop + 1 { _ = grip.pull(finger, at: offset, within: 0...turn.limit) }
            }
            path.append(turn.location(offset: grip.drawn(at: offset)))
        }
        return (path, turn.landing(from: grip.drawn(at: offset), velocity: -velocity, start: start)?.index)
    }

    // MARK: 跟手

    @Test("手指挪多少架子就翻多少，从头几点起就跟上，起步时不跳")
    func followsTheFinger() {
        for turn in Self.everywhere {
            for sign in [1.0, -1.0] {
                let path = drag(turn, from: 20, by: 120 * sign).path
                for (step, position) in path.enumerated() {
                    let travel = Double(step + 1)
                    let lag = travel - (position - 20) * sign * turn.layout.stride
                    #expect(lag > -1e-6 && lag < 1.1, "\(turn.layout.stride) \(travel)")
                    if travel >= 4 { #expect(abs(lag) < 1e-6) }
                    // 一点一点地拖，每一点架子也只动一点多，中间没有停住再跳一下的地方。
                    let before = step == 0 ? 20 : path[step - 1]
                    let moved = (position - before) * sign * turn.layout.stride
                    #expect(moved >= 0 && moved < 1.8, "\(turn.layout.stride) \(travel)")
                }
            }
        }
    }

    @Test("只差系统不补的那十点时，过了半张也会弹回去；补上以后拖过半张就是下一张")
    func halfARecordIsEnough() {
        for turn in Self.everywhere {
            let stride = turn.layout.stride
            let travel = (stride * 0.56).rounded(.up)
            #expect(drag(turn, from: 20, by: travel).landed == 21)
            #expect(drag(turn, from: 20, by: -travel).landed == 19)
            // 滚动视图自己报的位置还没过半张。
            let reported = turn.rest(at: 20).offset - (travel - Self.slop)
            #expect(turn.rest(near: reported).index == 20, "\(stride)")
            // 不到半张还是停在原来那一张。
            #expect(drag(turn, from: 20, by: (stride * 0.44).rounded(.down)).landed == 20)
        }
    }

    @Test("按着不动时手指自己晃一两点，架子几乎不动；横着划时不跟")
    func ignoresTremorAndSidewaysDrags() {
        for tremor in [0.5, 1, 1.5] {
            #expect(abs(QueueRackGrip.eased(tremor)) < tremor * 0.36)
            #expect(QueueRackGrip.eased(-tremor) == -QueueRackGrip.eased(tremor))
        }
        var grip = QueueRackGrip()
        grip.press(at: 500)
        // `#expect` 里不能直接调用会改自己的方法，先取结果。
        let sideways = grip.pull(3, sideways: 9, at: 500, within: 0...3_000)
        #expect(!sideways && grip.drawn(at: 500) == 500)
        // 斜着走以上下为主时照样跟。
        let slanted = grip.pull(8, sideways: 5, at: 500, within: 0...3_000)
        #expect(slanted && grip.drawn(at: 500) == 492)
        // 还没按下、已经拉到头，都不动。
        var idle = QueueRackGrip()
        let unpressed = idle.pull(8, at: 500, within: 0...3_000)
        #expect(!unpressed && idle.drawn(at: 500) == 500)
        var end = QueueRackGrip()
        end.press(at: 0)
        let beyond = end.pull(8, at: 0, within: 0...3_000)
        #expect(!beyond && end.drawn(at: 0) == 0)
    }

    @Test("从按钮上起手：挪过十点认出是拖动的那一下不跳，三十点以后一点对一点")
    func draggingFromAButton() {
        for turn in Self.everywhere {
            for sign in [1.0, -1.0] {
                let start = turn.rest(at: 20).offset
                var grip = QueueRackGrip()
                grip.press(at: start)
                var before = start
                for step in 10...120 {
                    let finger = Double(step) * sign
                    let followed = grip.pullFromButton(finger, at: start)
                    let drawn = grip.drawn(at: start)
                    #expect(followed && (before - drawn) * sign > 0 && abs(before - drawn) < 3, "\(finger)")
                    if step >= 30 { #expect(abs(drawn - (start - finger)) < 1e-9) }
                    before = drawn
                }
            }
        }
        // 滚动视图没有跟着动：拉过头尾由架子自己倾一点，松手也自己停住，不等系统回弹。
        let turn = Self.duoPane
        var grip = QueueRackGrip()
        grip.press(at: 0)
        let followed = grip.pullFromButton(60, at: 0)
        let tilted = turn.location(offset: grip.drawn(at: 0))
        #expect(followed && tilted > 39 && tilted < 39 + QueueRecordRackLayout.give)
        #expect(turn.landing(from: -60, velocity: -500, start: 100) == nil)
        #expect(turn.stop(from: -60, velocity: -500, start: 100).index == 39)
        #expect(turn.stop(from: turn.limit + 60, velocity: 900, start: turn.limit - 40).index == 0)
        #expect(turn.stop(from: turn.rest(at: 7).offset + 5, velocity: .nan, start: 0).index == 7)
        // 中间的和按在架子上一样。
        let start = turn.rest(at: 20).offset
        #expect(turn.stop(from: start - 40, velocity: -600, start: start) == turn.landing(from: start - 40, velocity: -600, start: start))
    }

    @Test("从按钮上起手，拨过一张停住再抬手，就停在那一张；没停住的照样接着翻")
    func restingFingerDoesNotFlick() {
        for turn in Self.everywhere {
            for sign in [1.0, -1.0] {
                let start = turn.rest(at: 20).offset
                let drawn = start - turn.layout.stride * 1.1 * sign
                // 手势在手指停住以后还报着停下以前的速度。
                let rested = QueueRackTurn.speed(ofFinger: 140 * sign, restedFor: 0.25)
                #expect(rested == 0)
                #expect(turn.stop(from: drawn, velocity: rested, start: start).index == 20 + Int(sign))
                let flicked = QueueRackTurn.speed(ofFinger: 900 * sign, restedFor: 0.016)
                #expect(flicked == -900 * sign)
                #expect((turn.stop(from: drawn, velocity: flicked, start: start).index - 20) * Int(sign) > 1)
            }
        }
        #expect(QueueRackTurn.speed(ofFinger: .nan, restedFor: 0) == 0)
        #expect(QueueRackTurn.speed(ofFinger: 1e9, restedFor: 0) == -12_000)
    }

    // MARK: 松手

    @Test("甩得越快翻得越远，总停在某一张上")
    func flicksLandOnARecord() throws {
        for turn in Self.everywhere {
            let start = turn.rest(at: 20).offset
            var farthest = 20
            for speed in [80.0, 200, 500, 900, 1_400] {
                let next = try #require(turn.landing(from: start - 20, velocity: -speed, start: start))
                #expect(next.index > 20 && next.index >= farthest)
                #expect(next.offset == turn.rest(at: next.index).offset)
                #expect(abs(next.offset - (start - 20 - speed * ScrollRestGrid.coast)) <= turn.layout.stride)
                let back = try #require(turn.landing(from: start + 20, velocity: speed, start: start))
                #expect(back.index == 40 - next.index)
                farthest = next.index
            }
            // 用力一甩也不会一下翻过几十张。
            #expect(farthest - 20 <= 16)
        }
    }

    @Test("往回带着松手不多翻；从两张之间接着甩，翻过起手的地方就够了")
    func flickDirection() {
        let turn = Self.duoPane
        let stride = turn.layout.stride
        let start = turn.rest(at: 20).offset
        // 往下拉出一截又往回推着松手，是想留在原处。
        #expect(turn.landing(from: start - stride * 0.4, velocity: 100, start: start)?.index == 20)
        // 停稳了再放开，停在最近的一张。
        #expect(turn.landing(from: start - stride * 1.3, velocity: 0, start: start)?.index == 21)
        // 按在第 20.4 张上轻轻往回一拨：第 20 张已经在后面了，不再多翻一张。
        let caught = turn.offset(of: 20.4)
        #expect(turn.landing(from: caught + 6, velocity: 90, start: caught)?.index == 20)
        #expect(turn.landing(from: caught - 6, velocity: -90, start: caught)?.index == 21)
        #expect(turn.landing(from: start, velocity: .nan, start: start) == nil)
    }

    @Test("甩多远、怎么停住，都和 App 里别处松手停到整格一样")
    func sameInertiaAsElsewhere() throws {
        for turn in Self.everywhere {
            let grid = turn.layout.rests(count: turn.count)
            let start = turn.rest(at: 20).offset
            for pulled in [-1.6, -0.3, 0.2, 0.9] {
                for velocity in [-1_500.0, -700, -300, 0, 60, 300, 700, 1_500] {
                    let offset = start + pulled * turn.layout.stride
                    let rest = try #require(turn.landing(from: offset, velocity: velocity, start: start))
                    let move = try #require(grid.landing(
                        from: offset, velocity: velocity, start: start, limit: turn.limit, container: 330, momentum: .inertia
                    ))
                    #expect(abs(rest.offset - move.offset) < 1e-9, "\(turn.layout.stride) \(pulled) \(velocity)")
                    let spring = try #require(move.spring)
                    let glide = turn.glide(from: offset, to: rest, velocity: velocity)
                    for elapsed in [0, 0.05, 0.2, 0.6] {
                        let share = (1 + (spring.rate - spring.initialVelocity) * elapsed) * exp(-spring.rate * elapsed)
                        let expected = move.offset - (move.offset - offset) * share
                        #expect(abs(turn.offset(of: glide.position(at: elapsed)) - expected) < 1e-6)
                    }
                }
            }
        }
    }

    @Test("松手以后接着手指的速度走：不先停一下，不往回退，也不冲过头")
    func keepsTheFingersSpeed() throws {
        for turn in Self.everywhere {
            let start = turn.rest(at: 20).offset, stride = turn.layout.stride
            for speed in [90.0, 300, 900, 1_400] {
                let offset = start - stride * 0.3
                let rest = try #require(turn.landing(from: offset, velocity: -speed, start: start))
                let glide = turn.glide(from: offset, to: rest, velocity: -speed)
                #expect(abs(glide.position(at: 0) - 20.3) < 1e-9)
                let first = (glide.position(at: 0.000_1) - glide.position(at: 0)) * stride / 0.000_1
                #expect(abs(first - speed) < speed * 0.02, "\(stride) \(speed) \(first)")
                var before = glide.position(at: 0)
                for step in 1...240 {
                    let position = glide.position(at: Double(step) / 60)
                    #expect(position >= before && position <= Double(rest.index))
                    before = position
                }
                #expect(glide.isSettled(at: glide.duration) && glide.duration < 2.6)
            }
        }
    }

    @Test("慢慢放开，四分之一秒就停住，马上点得中；轻轻一拨也不到半秒")
    func settlesQuickly() throws {
        for turn in Self.everywhere {
            let start = turn.rest(at: 20).offset, stride = turn.layout.stride
            for pulled in [0.2, 0.44, 0.56, 0.9] {
                let offset = start - pulled * stride
                let rest = try #require(turn.landing(from: offset, velocity: 0, start: start))
                let glide = turn.glide(from: offset, to: rest, velocity: 0)
                #expect(abs(glide.position(at: 0.25) - Double(rest.index)) <= 0.05, "\(stride) \(pulled)")
                #expect(!turn.isTurning(at: turn.offset(of: glide.position(at: 0.18)), toward: rest.offset))
                #expect(glide.duration < 0.55)
            }
            let flicked = start - stride * 0.3
            let next = try #require(turn.landing(from: flicked, velocity: -90, start: start))
            #expect(next.index == 21)
            #expect(abs(turn.glide(from: flicked, to: next, velocity: -90).position(at: 0.4) - 21) <= 0.05)
            // 点后排、定位：最多真的翻过六张，也只要三分之一秒。
            let far = turn.rest(at: 26)
            #expect(abs(turn.glide(from: start, to: far, velocity: nil).position(at: 0.35) - 26) <= 0.05)
        }
    }

    @Test("由系统回弹时，差的那点在路上抹平，不往回退，停稳时正好对上")
    func gapFadesOnTheWay() {
        for (gap, goal) in [(10, 1_580), (10, 2_420), (-10, 1_580), (-10, 2_420), (10, 1_992)] as [(Double, Double)] {
            var grip = QueueRackGrip()
            grip.press(at: 2_000)
            let followed = grip.pull(-gap, at: 2_000, within: 0...4_000)
            #expect(followed && grip.drawn(at: 2_000) == 2_000 + gap)
            grip.release(at: 2_000, toward: goal)
            #expect(abs(grip.drawn(at: 2_000) - (2_000 + gap)) < 1e-9)
            let direction = goal > 2_000 + gap ? 1.0 : -1
            var previous = grip.drawn(at: 2_000)
            for step in 1...50 {
                let drawn = grip.drawn(at: 2_000 + (goal - 2_000) * Double(step) / 50)
                #expect((drawn - previous) * direction > 0)
                previous = drawn
            }
            #expect(abs(previous - goal) < 1e-9)
            // 冲过头再回弹的那一下也不再差。
            #expect(grip.drawn(at: goal + (goal - 2_000) * 0.1) == goal + (goal - 2_000) * 0.1)
        }
        // 没有路可走：差的那点还在，等调用的人摆过去。
        var short = QueueRackGrip()
        short.press(at: 2_000)
        _ = short.pull(-8, at: 2_000, within: 0...4_000)
        short.release(at: 2_000, toward: 2_000)
        #expect(short.drawn(at: 2_000) == 2_008)
    }

    // MARK: 中途又按住

    @Test("滑到一半又按住：停在手底下，不回头也不再往前，从那里接着走")
    func catchingAMovingRack() throws {
        for turn in Self.everywhere {
            let start = turn.rest(at: 20).offset
            let goal = try #require(turn.landing(from: start - 9, velocity: -900, start: start))
            let caught = turn.glide(from: start - 9, to: goal, velocity: -900).position(at: 0.2)
            // 滚动视图一路照着画着的摆，按下时两边对得上。
            let offset = turn.offset(of: caught)
            #expect(turn.isTurning(at: offset, toward: goal.offset))
            var grip = QueueRackGrip()
            grip.press(at: offset)
            #expect(grip.drawn(at: offset) == offset)
            // 原地放开，停到最近的一张。
            let rest = try #require(turn.landing(from: offset, velocity: 0, start: offset))
            #expect(abs(rest.offset - offset) <= turn.layout.stride / 2)
            // 接着拖，从按住的地方算起。
            let followed = grip.pull(30, at: offset, within: 0...turn.limit)
            #expect(followed && abs(turn.location(offset: grip.drawn(at: offset)) - (caught + 30 / turn.layout.stride)) < 1e-9)
        }
        // 系统正回弹时按住也一样，差的那点停在当时的样子。
        var bouncing = QueueRackGrip()
        bouncing.press(at: 90)
        _ = bouncing.pull(9, at: 90, within: 0...3_000)
        bouncing.release(at: 90, toward: 0)
        let seen = bouncing.drawn(at: 40)
        bouncing.press(at: 40)
        #expect(abs(bouncing.drawn(at: 40) - seen) < 1e-9 && seen < 40)
    }

    @Test("还在翻时按下的那一下不算点中，看上去停稳了就算")
    func tapsOnAMovingRack() {
        let turn = Self.duoSheet
        let goal = turn.rest(at: 12).offset
        for records in [6.0, 1, 0.5, 0.2] {
            #expect(turn.isTurning(at: goal + records * turn.layout.stride, toward: goal))
            #expect(turn.isTurning(at: goal - records * turn.layout.stride, toward: goal))
        }
        for records in [0.1, 0.03, 0] {
            #expect(!turn.isTurning(at: goal + records * turn.layout.stride, toward: goal))
        }
    }

    // MARK: 头尾、一首、定位、换大小

    @Test("拨过头尾：弹出页里停在队尾那一张，别处交给系统回弹")
    func ends() {
        for turn in Self.everywhere {
            let last = turn.count - 1
            let inSheet = turn.layout.lead > 0
            #expect(turn.rest(near: -.infinity).index == last && turn.rest(near: .infinity).index == 0)
            #expect(turn.rest(at: 900).index == last && turn.rest(at: -3).index == 0)
            let end = turn.rest(at: last).offset
            #expect(turn.landing(from: end + 5, velocity: -1_500, start: end + 60)?.index == (inSheet ? last : nil))
            #expect(turn.landing(from: end - 40, velocity: 0, start: end)?.index == (inSheet ? last : nil))
            #expect(turn.landing(from: turn.limit - 5, velocity: 900, start: turn.limit - 60) == nil)
            #expect(turn.landing(from: turn.limit + 20, velocity: 0, start: turn.limit) == nil)
            // 停在队尾再往下甩，还在队尾。
            #expect(turn.landing(from: end, velocity: -100, start: end)?.index == (inSheet ? last : nil))
            // 刚拉过头一点就往回甩，也停在整张上。
            #expect((turn.landing(from: turn.limit + 6, velocity: -700, start: turn.limit)?.index ?? 0) > 0)
        }
    }

    @Test("在队尾甩得再猛，弹出页里也停在最后一张，不往上方垫着的那一段里滑")
    func hardFlicksAtTheEnd() throws {
        for turn in [Self.duoSheet, Self.phoneSheet] {
            let last = turn.count - 1
            let end = turn.rest(at: last).offset, nearby = turn.rest(at: last - 5).offset
            for speed in [1_500.0, 6_020, 8_000, 12_000] {
                for (from, start) in [(end - 10, end), (end, end), (nearby, nearby)] {
                    let rest = try #require(turn.landing(from: from, velocity: -speed, start: start), "\(speed)")
                    #expect(rest.index == last)
                    // 一路都没有比手指拉到的地方更靠上。
                    let glide = turn.glide(from: from, to: rest, velocity: -speed)
                    for step in 0...60 {
                        #expect(turn.offset(of: glide.position(at: Double(step) / 60)) >= min(from, end) - 1e-6)
                    }
                }
            }
        }
    }

    @Test("拉过头尾再松手，从画着的地方弹回来，马上往回推头几点就翻得动")
    func returningFromPastTheEnd() throws {
        for turn in [Self.duoSheet, Self.phoneSheet] {
            let last = turn.count - 1, end = turn.rest(at: last).offset
            for past in [20.0, 150, 400] {
                let rest = try #require(turn.landing(from: end - past, velocity: 0, start: end))
                let glide = turn.glide(from: end - past, to: rest, velocity: 0)
                #expect(rest.index == last && abs(glide.position(at: 0) - turn.location(offset: end - past)) < 1e-9)
                // 照滚动距离走回来的话，这时还有几十点推不动。
                #expect(end - turn.offset(of: glide.position(at: 0.25)) < 3, "\(past)")
            }
            // 松手时还在往外拉，也直接弹回来，不再往外倾。
            let glide = turn.glide(from: end - 30, to: turn.rest(at: last), velocity: -3_000)
            #expect(glide.position(at: 0.02) < glide.position(at: 0))
        }
    }

    @Test("画在哪和滚了多远来回换算，拉过头尾也对得上")
    func offsetsRoundTrip() {
        for turn in Self.everywhere {
            let end = turn.rest(at: turn.count - 1).offset
            for offset in [end - 400, end - 150, end - 6, end, end + 30, turn.limit - 50, turn.limit, turn.limit + 8, turn.limit + 200] {
                let position = turn.location(offset: offset)
                #expect(abs(turn.offset(of: position) - offset) < 1e-6, "\(offset)")
            }
            // 首数刚变少、还没重新定位的那一刻，按最后一张摆。
            #expect(turn.offset(of: Double(turn.count) + 6) == end)
        }
    }

    @Test("只有一首时没有可翻的，上下拖留给弹出页和播放页")
    func oneSong() {
        for height in [250.0, 330, 510, 740] {
            let turn = QueueRackTurn(layout: .init(width: 380, height: height), count: 1)
            #expect(!turn.canTurn && turn.limit == 0)
            #expect(turn.landing(from: 0, velocity: -2_000, start: 0) == nil)
            #expect(turn.rest(near: 300) == .init(index: 0, offset: 0))
        }
        #expect(QueueRackTurn(layout: .init(width: 380, height: 510), count: 2).canTurn)
    }

    @Test("定位很远的一首先跳到跟前，近的一路翻过去")
    func farRecordsAreApproached() throws {
        let turn = QueueRackTurn(layout: .init(width: 400, height: 510), count: 500_000)
        let from = turn.rest(at: 1_200).offset
        for index in [1_195, 1_199, 1_201, 1_206] { #expect(turn.glideStart(from: from, to: turn.rest(at: index)) == nil) }
        for index in [0, 900, 1_300, 499_999] {
            let rest = turn.rest(at: index)
            let start = try #require(turn.glideStart(from: from, to: rest))
            #expect(abs(turn.location(offset: start) - Double(index)) <= QueueRackTurn.longestGlide + 1e-6)
            // 从原来那一侧翻过去。
            #expect((start - rest.offset) * (from - rest.offset) > 0)
        }
    }

    @Test("开合、拉高、换了首数以后重新摆，停着的还是原来那一张")
    func survivesResizing() {
        for turn in Self.everywhere {
            for other in Self.everywhere {
                for position in [0.0, 12, 12.4, 39] {
                    let drawn = other.offset(of: turn.location(offset: turn.offset(of: position)))
                    #expect(abs(other.location(offset: drawn) - position) < 1e-9)
                }
            }
        }
        // 正按着时换了大小：画着的还是那一张，手指接着往下拉还是一点对一点。
        var grip = QueueRackGrip()
        grip.press(at: Self.duoSheet.offset(of: 12.4))
        let offset = Self.duoSheet.offset(of: 12.4)
        grip.rebase(to: Self.duoPane.offset(of: 12.4), at: offset)
        #expect(abs(Self.duoPane.location(offset: grip.drawn(at: offset)) - 12.4) < 1e-9)
        let followed = grip.pull(Self.duoPane.layout.stride, at: offset, within: 0...Self.duoPane.limit)
        #expect(followed && abs(Self.duoPane.location(offset: grip.drawn(at: offset)) - 13.4) < 1e-9)
    }

    @Test("停住或者慢慢看时，面前那张换成清楚的大图；快速拨过去的不换")
    func readablePace() {
        func moved(_ pointsPerSecond: Double) -> Double { pointsPerSecond * QueueRackTurn.glance / Self.duoSheet.layout.stride }
        #expect(QueueRackTurn.isReadable(moved: 0) && QueueRackTurn.isReadable(moved: -moved(140)))
        #expect(!QueueRackTurn.isReadable(moved: moved(600)) && !QueueRackTurn.isReadable(moved: -moved(1_500)))
    }

    @Test("五十万首的队列也停得准")
    func largeQueue() {
        let turn = QueueRackTurn(layout: .init(width: 212, height: 330, inSheet: true), count: 500_000)
        for index in [0, 3, 250_000, 499_999] {
            let offset = turn.rest(at: index).offset
            #expect(turn.rest(near: offset) == turn.rest(at: index))
            #expect(abs(turn.location(offset: offset) - Double(index)) < 1e-6)
        }
        let start = turn.rest(at: 250_000).offset
        #expect(turn.landing(from: start - 12, velocity: -90, start: start)?.index == 250_001)
    }

    @Test("封套和黑胶按格子轮着用，同时露出来的几张从不撞在一格里")
    func cellsNeverCollide() {
        let layout = QueueRecordRackLayout(width: 400, height: 510)
        for count in [1, 2, 9, 40] {
            for position in stride(from: 0.0, through: Double(count - 1), by: 0.5) {
                let sleeves = layout.visible(at: position, count: count)
                #expect(Set(sleeves.map { $0 % QueueRecordRackLayout.visibleLimit }).count == sleeves.count)
                let focused = Int(position.rounded())
                let discs = QueueRecordRackLayout.discs(around: focused, count: count)
                #expect(discs.contains(focused) && discs.lowerBound >= 0 && discs.upperBound <= count)
                #expect(Set(discs.map { $0 % QueueRecordRackLayout.discLimit }).count == discs.count)
                // 翻动途中探出来的两张都已经备着。
                #expect(discs.contains(Int(position)) && discs.contains(min(count - 1, Int(position.rounded(.up)))))
            }
        }
        #expect(QueueRecordRackLayout.discs(around: 7, count: 3) == 1..<3)
        #expect(QueueRecordRackLayout.discs(around: 0, count: 0).isEmpty)
    }
}

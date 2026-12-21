import SwiftUI
import UIKit

private struct SweepBounds<ID: Hashable>: PreferenceKey {
    static var defaultValue: [ID:CGRect] { [:] }
    static func reduce(value: inout [ID:CGRect], nextValue: () -> [ID:CGRect]) {
        value.merge(nextValue(),uniquingKeysWith: { _,new in new })
    }
}

extension View {
    func sweepItem<ID:Hashable>(_ id:ID, enabled:Bool = true) -> some View {
        background {
            if enabled {
                GeometryReader { g in
                    Color.clear.preference(key:SweepBounds<ID>.self,value:[id:g.frame(in:.named("sweepCells"))])
                }
            }
        }
    }

    func sweepSelection<ID:Hashable>(_ ids:[ID], selection:Binding<Set<ID>>, enabled:Bool = true, list:Bool = false) -> some View {
        coordinateSpace(name:"sweepCells").backgroundPreferenceValue(SweepBounds<ID>.self) { frames in
            if enabled {
                SweepHost(ids:ids,frames:frames,selection:selection,list:list)
                    .allowsHitTesting(false)
            }
        }
    }
}

private struct SweepHost<ID:Hashable>: UIViewRepresentable {
    let ids:[ID]
    let frames:[ID:CGRect]
    let selection:Binding<Set<ID>>
    let list:Bool

    func makeUIView(context:Context) -> SweepRecognizerView { SweepRecognizerView() }
    func updateUIView(_ view:SweepRecognizerView,context:Context) {
        view.list = list
        view.hit = { point in
            guard let cell = frames.first(where:{ $0.value.contains(point) }),
                  let index = ids.firstIndex(of:cell.key) else { return nil }
            return (index,cell.value)
        }
        view.start = { index in
            let original = selection.wrappedValue
            let removing = original.contains(ids[index])
            return { end in
                guard let end else { selection.wrappedValue = original; return }
                guard ids.indices.contains(end) else { return }
                let range = ids[min(index,end)...max(index,end)]
                selection.wrappedValue = removing ? original.subtracting(range) : original.union(range)
            }
        }
        if view.order != ids.map({ AnyHashable($0) }) {
            view.endSweep()
            view.order = ids.map { AnyHashable($0) }
        }
    }
    static func dismantleUIView(_ view:SweepRecognizerView,coordinator:()) { view.detach() }
}

private final class SweepRecognizerView: UIView, UIGestureRecognizerDelegate {
    var order:[AnyHashable] = []
    var hit: ((CGPoint)->(Int,CGRect)?)?
    var start: ((Int)->((Int?)->Void))?
    var list = false
    private weak var scroll:UIScrollView?
    private lazy var pan = UIPanGestureRecognizer(target:self,action:#selector(moveFinger))
    private var originIndex = 0
    private var previous:Int?
    private var applyRange: ((Int?)->Void)?
    private var clock:CADisplayLink?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        detach()
        guard window != nil else { return }
        var parent = superview
        while let v = parent {
            if let s = v as? UIScrollView {
                scroll = s
                pan.maximumNumberOfTouches = 1
                pan.delegate = self
                s.addGestureRecognizer(pan)
                s.panGestureRecognizer.require(toFail:pan)
                break
            }
            parent = v.superview
        }
    }

    func detach() {
        endSweep()
        scroll?.removeGestureRecognizer(pan)
        scroll = nil
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer:UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === pan else { return super.gestureRecognizerShouldBegin(gestureRecognizer) }
        let delta = pan.translation(in:self)
        let point = pan.location(in:self)
        let origin = CGPoint(x:point.x-delta.x,y:point.y-delta.y)
        guard let (index,cell) = hit?(origin) else { return false }
        originIndex = index
        let fromCheck = origin.x-cell.minX < 44 && (list || origin.y-cell.minY < 44)
        return fromCheck || abs(delta.x) > abs(delta.y)
    }

    @objc private func moveFinger() {
        switch pan.state {
        case .began:
            applyRange = start?(originIndex)
            previous = originIndex
            applyRange?(originIndex)
            let display = CADisplayLink(target:self,selector:#selector(tick))
            display.add(to:.main,forMode:.common)
            clock = display
            updateRange()
        case .changed: updateRange()
        case .ended: updateRange(); endSweep()
        default: applyRange?(nil); endSweep()
        }
    }

    func endSweep() {
        clock?.invalidate()
        clock = nil
        previous = nil
        applyRange = nil
    }

    private func updateRange() {
        guard let (index,_) = hit?(pan.location(in:self)), index != previous else { return }
        previous = index
        applyRange?(index)
    }

    @objc private func tick() {
        guard let scroll, let clock else { return }
        let y = pan.location(in:scroll).y - scroll.bounds.minY
        let speed = min(1,max(-1,(y-48)/48)) * (y < 48 ? 1 : 0)
            + max(0,min(1,(y-scroll.bounds.height+48)/48))
        guard speed != 0 else { return }
        let lower = -scroll.adjustedContentInset.top
        let upper = max(lower,scroll.contentSize.height-scroll.bounds.height+scroll.adjustedContentInset.bottom)
        let next = min(upper,max(lower,scroll.contentOffset.y + speed * 640 * CGFloat(clock.targetTimestamp-clock.timestamp)))
        scroll.contentOffset.y = next
        updateRange()
    }
}

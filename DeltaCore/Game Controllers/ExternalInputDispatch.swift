//
//  ExternalInputDispatch.swift
//  DeltaCore
//
//  HID callbacks run on `queue`. UIKit / emulator cores are hopped to the main thread.
//

import Foundation

/// Destination for external (MFi / keyboard) controller events.
public enum ExternalInputSink: Int {
    /// System UI navigation (FocusKit). Digital edges only.
    case focusKit
    /// Live emulation: mapped game inputs + function-key mappings.
    case gameplay
    /// Controller mapping UI is capturing physical keys.
    case mapping
    /// Drop events (still track pressed state to avoid stuck keys).
    case none
}

/// What to do with one receiver for a physical controller edge.
/// Nil policy means every receiver is delivered, which is the iOS path.
public enum ExternalInputDelivery {
    case deliver
    case drop
    /// Keep the mapped event until `flushHeldActivations` / `flushHeldDeactivations` or `discardHeld`.
    case hold
}

public enum ExternalInputDispatch {
    private static let specificKey = DispatchSpecificKey<UInt8>()
    private static let sinkLock = NSLock()
    private static let hookLock = NSLock()
    private static let heldLock = NSLock()
    private static var _sink: ExternalInputSink = .focusKit
    private static var _physicalMonitor: ((GameController, Input, Bool, Double) -> Void)?
    private static var _deliveryPolicy: ((GameController, GameControllerReceiver, Input) -> ExternalInputDelivery)?
    private static var held: [ObjectIdentifier: [HeldDelivery]] = [:]

    public static let queue: DispatchQueue = {
        let queue = DispatchQueue(label: "com.manicemu.external-input", qos: .userInteractive)
        queue.setSpecific(key: specificKey, value: 1)
        return queue
    }()

    public static var isOnQueue: Bool {
        DispatchQueue.getSpecific(key: specificKey) != nil
    }

    public static var sink: ExternalInputSink {
        get {
            sinkLock.lock()
            defer { sinkLock.unlock() }
            return _sink
        }
        set {
            sinkLock.lock()
            let old = _sink
            _sink = newValue
            sinkLock.unlock()
            if old != newValue {
                AnalogInputCoalescer.shared.cancelPending()
            }
        }
    }

    /// One call per physical press, release, or stick sample. Not invoked when nil.
    /// Runs on the HID queue, after that edge has been held or queued.
    public static var physicalMonitor: ((GameController, Input, Bool, Double) -> Void)? {
        get {
            hookLock.lock()
            defer { hookLock.unlock() }
            return _physicalMonitor
        }
        set {
            hookLock.lock()
            _physicalMonitor = newValue
            hookLock.unlock()
        }
    }

    /// Per-receiver gate. Nil delivers everyone and does not allocate a hold queue.
    /// Runs on the HID queue. Return `.hold` only for events flushed later on the main thread.
    public static var deliveryPolicy: ((GameController, GameControllerReceiver, Input) -> ExternalInputDelivery)? {
        get {
            hookLock.lock()
            defer { hookLock.unlock() }
            return _deliveryPolicy
        }
        set {
            hookLock.lock()
            _deliveryPolicy = newValue
            hookLock.unlock()
        }
    }

    /// Receivers on the HID queue (PlayVC / cores / mapping UI). Skin stays on main and is always delivered.
    public static var shouldDeliverReceivers: Bool {
        if !isOnQueue { return true }
        switch sink {
        case .gameplay, .mapping: return true
        case .focusKit, .none: return false
        }
    }

    public static func async(_ work: @escaping () -> Void) {
        if isOnQueue {
            work()
        } else {
            queue.async(execute: work)
        }
    }

    public static func performOnMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    static func decision(controller: GameController, receiver: GameControllerReceiver, physical: Input) -> ExternalInputDelivery {
        hookLock.lock()
        let policy = _deliveryPolicy
        hookLock.unlock()
        guard let policy else { return .deliver }
        return policy(controller, receiver, physical)
    }

    static func observePhysical(controller: GameController, input: Input, pressed: Bool, value: Double) {
        hookLock.lock()
        let monitor = _physicalMonitor
        hookLock.unlock()
        monitor?(controller, input, pressed, value)
    }

    static func hold(controller: GameController, receiver: GameControllerReceiver, input: Input, value: Double, isActivate: Bool, physicalIsContinuous: Bool, physical: Input) {
        let id = ObjectIdentifier(controller as AnyObject)
        let event = HeldDelivery(receiver: receiver,
                                  input: AnyInput(input),
                                  value: value,
                                  isActivate: isActivate,
                                  physicalIsContinuous: physicalIsContinuous,
                                  physical: AnyInput(physical))
        heldLock.lock()
        held[id, default: []].append(event)
        heldLock.unlock()
    }

    /// Deliver held presses for this controller. Releases stay queued so a tap can last a frame.
    public static func flushHeldActivations(for controller: GameController) {
        for event in takeHeld(controller: controller, activations: true) {
            guard let receiver = event.receiver else { continue }
            deliverActivate(controller: controller,
                            receiver: receiver,
                            input: event.input,
                            value: event.value,
                            physicalIsContinuous: event.physicalIsContinuous,
                            physical: event.physical)
        }
    }

    /// Deliver held releases for this controller.
    public static func flushHeldDeactivations(for controller: GameController) {
        for event in takeHeld(controller: controller, activations: false) {
            guard let receiver = event.receiver else { continue }
            deliverDeactivate(controller: controller,
                              receiver: receiver,
                              input: event.input,
                              physicalIsContinuous: event.physicalIsContinuous,
                              physical: event.physical)
        }
    }

    /// Drop held events. Used when a long-press must never reach the core.
    public static func discardHeld(for controller: GameController) {
        let id = ObjectIdentifier(controller as AnyObject)
        heldLock.lock()
        held[id] = nil
        heldLock.unlock()
    }

    /// Drop held presses only. A release still owed to the core stays queued.
    public static func discardHeldActivations(for controller: GameController) {
        let id = ObjectIdentifier(controller as AnyObject)
        heldLock.lock()
        defer { heldLock.unlock() }
        guard var events = held[id] else { return }
        events.removeAll { $0.isActivate }
        if events.isEmpty {
            held[id] = nil
        } else {
            held[id] = events
        }
    }

    /// Drop stick samples not yet flushed for one controller. Other controllers stay queued.
    public static func cancelPendingAnalog(for controller: GameController) {
        AnalogInputCoalescer.shared.cancelPending(controller: controller)
    }

    private static func takeHeld(controller: GameController, activations: Bool) -> [HeldDelivery] {
        let id = ObjectIdentifier(controller as AnyObject)
        heldLock.lock()
        defer { heldLock.unlock() }
        guard var events = held[id] else { return [] }
        let taken = events.filter { $0.isActivate == activations }
        events.removeAll { $0.isActivate == activations }
        if events.isEmpty {
            held[id] = nil
        } else {
            held[id] = events
        }
        return taken
    }

    static func deliverActivate(controller: GameController, receiver: GameControllerReceiver, input: Input, value: Double, physicalIsContinuous: Bool, physical: Input) {
        guard shouldDeliverReceivers else { return }
        let mapped = AnyInput(input)
        let physicalInput = AnyInput(physical)
        if isOnQueue {
            if physicalIsContinuous {
                AnalogInputCoalescer.shared.enqueue(controller: controller, receiver: receiver, input: mapped, value: value, isActivate: true, physical: physicalInput)
            } else {
                DispatchQueue.main.async {
                    // The gate may have closed after this edge was queued.
                    guard decision(controller: controller, receiver: receiver, physical: physicalInput) != .drop else { return }
                    receiver.gameController(controller, didActivate: mapped, value: value)
                }
            }
        } else {
            guard decision(controller: controller, receiver: receiver, physical: physicalInput) != .drop else { return }
            receiver.gameController(controller, didActivate: mapped, value: value)
        }
    }

    static func deliverDeactivate(controller: GameController, receiver: GameControllerReceiver, input: Input, physicalIsContinuous: Bool, physical: Input) {
        guard shouldDeliverReceivers else { return }
        let mapped = AnyInput(input)
        let physicalInput = AnyInput(physical)
        if isOnQueue {
            if physicalIsContinuous {
                AnalogInputCoalescer.shared.enqueue(controller: controller, receiver: receiver, input: mapped, value: 0, isActivate: false, physical: physicalInput)
            } else {
                DispatchQueue.main.async {
                    guard decision(controller: controller, receiver: receiver, physical: physicalInput) != .drop else { return }
                    receiver.gameController(controller, didDeactivate: mapped)
                }
            }
        } else {
            guard decision(controller: controller, receiver: receiver, physical: physicalInput) != .drop else { return }
            receiver.gameController(controller, didDeactivate: mapped)
        }
    }
}

/// A mapped edge waiting on a long-press decision. Classes so the receiver can be weak.
private final class HeldDelivery {
    weak var receiver: GameControllerReceiver?
    let input: AnyInput
    let value: Double
    let isActivate: Bool
    let physicalIsContinuous: Bool
    let physical: AnyInput

    init(receiver: GameControllerReceiver, input: AnyInput, value: Double, isActivate: Bool, physicalIsContinuous: Bool, physical: AnyInput) {
        self.receiver = receiver
        self.input = input
        self.value = value
        self.isActivate = isActivate
        self.physicalIsContinuous = physicalIsContinuous
        self.physical = physical
    }
}

/// Last analog sample per (controller, receiver, input) is flushed once per main runloop.
final class AnalogInputCoalescer {
    static let shared = AnalogInputCoalescer()

    private struct Key: Hashable {
        let controller: ObjectIdentifier
        let receiver: ObjectIdentifier
        let inputType: String
        let inputName: String
    }

    private struct Event {
        let controller: GameController
        let receiver: GameControllerReceiver
        let input: AnyInput
        var value: Double
        var isActivate: Bool
        let physical: AnyInput
    }

    private let lock = NSLock()
    private var pending: [Key: Event] = [:]
    private var scheduled = false

    private init() {}

    func enqueue(controller: GameController, receiver: GameControllerReceiver, input: Input, value: Double, isActivate: Bool, physical: Input) {
        let key = Key(
            controller: ObjectIdentifier(controller),
            receiver: ObjectIdentifier(receiver as AnyObject),
            inputType: input.type.rawValue,
            inputName: input.stringValue
        )
        lock.lock()
        pending[key] = Event(controller: controller, receiver: receiver, input: AnyInput(input), value: value, isActivate: isActivate, physical: AnyInput(physical))
        let needsSchedule = !scheduled
        scheduled = true
        lock.unlock()
        if needsSchedule {
            DispatchQueue.main.async { [weak self] in
                self?.flush()
            }
        }
    }

    func cancelPending() {
        lock.lock()
        pending.removeAll(keepingCapacity: true)
        scheduled = false
        lock.unlock()
    }

    /// Removes one controller's samples. A flush already queued still runs; it re-checks the gate.
    func cancelPending(controller: GameController) {
        let id = ObjectIdentifier(controller)
        lock.lock()
        pending = pending.filter { $0.key.controller != id }
        if pending.isEmpty {
            scheduled = false
        }
        lock.unlock()
    }

    private func flush() {
        lock.lock()
        let events = Array(pending.values)
        pending.removeAll(keepingCapacity: true)
        scheduled = false
        lock.unlock()
        for event in events {
            if ExternalInputDispatch.decision(controller: event.controller, receiver: event.receiver, physical: event.physical) == .drop {
                continue
            }
            if event.isActivate {
                event.receiver.gameController(event.controller, didActivate: event.input, value: event.value)
            } else {
                event.receiver.gameController(event.controller, didDeactivate: event.input)
            }
        }
    }
}

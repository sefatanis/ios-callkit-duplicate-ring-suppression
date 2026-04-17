//
//  ExampleUsage.swift
//
//  Minimal example of using CallKitDeduplicator across two transport
//  paths: PushKit VoIP pushes and ordinary remote notifications
//  (e.g. FCM alerts, APNs background pushes).
//
//  This is illustrative only — real apps will have App Group
//  coordination, NSE integration, and richer call metadata.
//

import CallKit
import PushKit
import UIKit

final class CallDispatcher: NSObject {

    static let shared = CallDispatcher()

    let provider: CXProvider
    let dedup: CallKitDeduplicator
    private let voipRegistry = PKPushRegistry(queue: .main)

    override init() {
        let config = CXProviderConfiguration()
        config.supportsVideo = true
        config.maximumCallGroups = 2       // enables iOS native Call Waiting
        config.maximumCallsPerCallGroup = 1
        config.supportedHandleTypes = [.generic]

        self.provider = CXProvider(configuration: config)
        self.dedup = CallKitDeduplicator(provider: provider)

        super.init()

        voipRegistry.delegate = self
        voipRegistry.desiredPushTypes = [.voIP]
    }

    // MARK: - Transport Path 1: PushKit VoIP

    fileprivate func handlePushKit(payload: PKPushPayload) {
        guard let callId = payload.dictionaryPayload["callId"] as? String,
              !callId.isEmpty else { return }

        if dedup.claim(callId: callId) {
            reportRealCall(callId: callId, payload: payload.dictionaryPayload)
        } else {
            dedup.suppressDuplicate(callId: callId)
        }
    }

    // MARK: - Transport Path 2: Remote Notification (FCM / APNs alert)

    func handleRemoteNotification(userInfo: [AnyHashable: Any]) {
        guard let callId = userInfo["callId"] as? String,
              !callId.isEmpty,
              (userInfo["type"] as? String) == "call.invite" else { return }

        if dedup.claim(callId: callId) {
            reportRealCall(callId: callId, payload: userInfo)
        } else {
            dedup.suppressDuplicate(callId: callId)
        }
    }

    // MARK: - Reporting a Real Call

    private func reportRealCall(callId: String, payload: [AnyHashable: Any]) {
        let uuid = deterministicUUID(from: callId)

        let update = CXCallUpdate()
        update.localizedCallerName = payload["callerName"] as? String ?? "Unknown"
        update.hasVideo = (payload["isVideo"] as? Bool) ?? false
        update.remoteHandle = CXHandle(
            type: .generic,
            value: payload["callerId"] as? String ?? callId
        )

        provider.reportNewIncomingCall(with: uuid, update: update) { error in
            if let error = error {
                print("reportNewIncomingCall failed: \(error)")
            }
        }
    }
}

// MARK: - PushKit Delegate

extension CallDispatcher: PKPushRegistryDelegate {

    func pushRegistry(_ registry: PKPushRegistry,
                      didUpdate pushCredentials: PKPushCredentials,
                      for type: PKPushType) {
        // Upload `pushCredentials.token` to your backend here.
    }

    func pushRegistry(_ registry: PKPushRegistry,
                      didReceiveIncomingPushWith payload: PKPushPayload,
                      for type: PKPushType,
                      completion: @escaping () -> Void) {
        handlePushKit(payload: payload)
        // iOS 13+ requires completion AFTER reportNewIncomingCall has
        // been called. Both `claim → reportRealCall` and
        // `suppressDuplicate` satisfy this contract.
        completion()
    }
}

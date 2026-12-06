//
//  PodStateTests.swift
//  OmniTests
//
//  From OmniBLE/OmniBLETests/PodStateTests.swift
//  Created by Pete Schwamb on 10/13/17.
//  Copyright © 2017 Pete Schwamb. All rights reserved.
//

import XCTest
import LoopKit
@testable import OmnipodKit

class PodStateTests: XCTestCase {
    
    func testErrorResponse() {
        do {
            let errorResponse = try ErrorResponse(encodedData: Data(hexadecimalString: "0603070008019a")!)

            switch errorResponse.errorResponseType {
            case .nonretryableError(let errorCode, let faultEventCode, let podProgress):
                XCTAssertEqual(7, errorCode)
                XCTAssertEqual(.noFaults, faultEventCode.faultType)
                XCTAssertEqual(.aboveFiftyUnits, podProgress)
                break
            default:
                XCTFail("Unexpected bad nonce response")
                break
            }
        } catch (let error) {
            XCTFail("message decoding threw error: \(error)")
        }
    }

    func testLTKAndBLEIdentifierDecodeIndependently() throws {
        let ltk = Data(hexadecimalString: "fedcba98765432100123456789abcdef")!
        let handle = "0B1D2C3E-0000-4000-8000-00000000A001"
        let pod = PodState(address: 0x17A6219A, firmwareVersion: "4.10.0", iFirmwareVersion: "1.1.0",
                           lotNo: 43620, lotSeq: 560313, insulinType: .novolog, podType: dashType,
                           ltk: ltk, bleIdentifier: handle)

        var withoutHandle = pod.rawValue
        withoutHandle.removeValue(forKey: "bleIdentifier")
        let decodedWithoutHandle = try XCTUnwrap(PodState(rawValue: withoutHandle))
        XCTAssertEqual(decodedWithoutHandle.ltk, ltk)
        XCTAssertNil(decodedWithoutHandle.bleIdentifier)

        var withoutKey = pod.rawValue
        withoutKey.removeValue(forKey: "ltk")
        let decodedWithoutKey = try XCTUnwrap(PodState(rawValue: withoutKey))
        XCTAssertNil(decodedWithoutKey.ltk)
        XCTAssertEqual(decodedWithoutKey.bleIdentifier, handle)
    }

    func testCancelAfterScheduledEndAppliesBolusNotDelivered() {
        var podState = PodState(address: 521580830, firmwareVersion: "2.7.0", iFirmwareVersion: "2.7.0", lotNo: 43620, lotSeq: 560313, insulinType: .novolog, podType: dashType, ltk: Data(hexadecimalString: "fedcba98765432100123456789abcdef")!, bleIdentifier: "0000-0000")
        let start = Date().addingTimeInterval(.hours(-1))
        podState.unfinalizedBolus = UnfinalizedDose(decisionId: nil, bolusAmount: 4, startTime: start, scheduledCertainty: .certain, insulinType: .novolog)
        let rate = podState.unfinalizedBolus!.rate

        _ = podState.handleCancelDosing(deliveryType: .all, bolusNotDelivered: 1.8, at: Date())

        XCTAssertEqual(2.2, podState.unfinalizedBolus!.units, accuracy: 0.01)
        XCTAssertEqual(start.addingTimeInterval(.hours(2.2 / rate)).timeIntervalSince1970, podState.unfinalizedBolus!.finishTime!.timeIntervalSince1970, accuracy: 1)
    }

    private func endedAfterTheClockIsSetBack(_ dose: UnfinalizedDose, at now: Date) throws -> UnfinalizedDose {
        var podState = PodState(address: 521580830, firmwareVersion: "2.7.0", iFirmwareVersion: "2.7.0", lotNo: 139173265, lotSeq: 560313, insulinType: .novolog, podType: dashType, ltk: Data(hexadecimalString: "fedcba98765432100123456789abcdef")!, bleIdentifier: "0000-0000")
        if dose.doseType == .bolus { podState.unfinalizedBolus = dose } else { podState.unfinalizedTempBasal = dose }
        let status = try StatusResponse(encodedData: Data(hexadecimalString: "1d19050ec82c08376f9801dc")!)
        XCTAssertEqual(.scheduledBasal, status.deliveryStatus)
        podState.updateFromStatusResponse(status, at: now)
        XCTAssertNil(podState.unfinalizedBolus)
        XCTAssertNil(podState.unfinalizedTempBasal)
        return try XCTUnwrap(podState.finalizedDoses.first)
    }

    func testABolusEndedBeforeItsStartCountsAllOfItEndingNow() throws {
        let now = Date()
        // Started while the clock was an hour ahead
        let bolus = UnfinalizedDose(doseId: nil, bolusAmount: 0.15, startTime: now.addingTimeInterval(.minutes(55)), scheduledCertainty: .certain, insulinType: .novolog, automatic: true)

        let dose = try endedAfterTheClockIsSetBack(bolus, at: now)

        XCTAssertEqual(now, dose.finishTime)
        XCTAssertEqual(bolus.duration, dose.duration)
        XCTAssertEqual(0.15, DoseEntry(dose).deliveredUnits)
    }

    func testAHighTempEndedBeforeItsStartCountsAllOfItEndingNow() throws {
        let now = Date()
        let tempBasal = UnfinalizedDose(doseId: nil, tempBasalRate: 1, startTime: now.addingTimeInterval(.minutes(55)), duration: .minutes(30), isHighTemp: true, automatic: true, scheduledCertainty: .certain, insulinType: .novolog)

        let dose = try endedAfterTheClockIsSetBack(tempBasal, at: now)

        XCTAssertEqual(now, dose.finishTime)
        XCTAssertEqual(.minutes(30), dose.duration)
        let entry = DoseEntry(dose)
        XCTAssertEqual(0.5, entry.deliveredUnits)
        XCTAssertEqual(1, entry.unitsPerHour, accuracy: 0.001)
    }

    func testALowTempEndedBeforeItsStartReducesNothing() throws {
        let now = Date()
        let tempBasal = UnfinalizedDose(doseId: nil, tempBasalRate: 0, startTime: now.addingTimeInterval(.minutes(55)), duration: .minutes(30), isHighTemp: false, automatic: true, scheduledCertainty: .certain, insulinType: .novolog)

        let dose = try endedAfterTheClockIsSetBack(tempBasal, at: now)

        XCTAssertEqual(now, dose.startTime)
        XCTAssertEqual(0, dose.duration)
        XCTAssertEqual(0, DoseEntry(dose).netBasalUnits)
    }

    func testDosesSavedWithANegativeDurationAreRestoredCountingTheMostInsulin() throws {
        let start = Date()
        let finishedAt = start.addingTimeInterval(-3334.3)
        func restored(_ dose: UnfinalizedDose) throws -> UnfinalizedDose {
            var raw = dose.rawValue
            raw["duration"] = -3334.3
            return try XCTUnwrap(UnfinalizedDose(rawValue: raw))
        }

        let bolus = try restored(UnfinalizedDose(doseId: nil, bolusAmount: 0.15, startTime: start, scheduledCertainty: .certain, insulinType: .novolog, automatic: true))
        XCTAssertEqual(finishedAt, bolus.finishTime)
        XCTAssertEqual(0.15 / Pod.bolusDeliveryRate, bolus.duration)
        XCTAssertEqual(0.15, DoseEntry(bolus).deliveredUnits)

        let highTemp = try restored(UnfinalizedDose(doseId: nil, tempBasalRate: 0.95, startTime: start, duration: .minutes(30), isHighTemp: true, automatic: true, scheduledCertainty: .certain, insulinType: .novolog))
        XCTAssertEqual(finishedAt, highTemp.finishTime)
        XCTAssertEqual(.minutes(30), highTemp.duration)
        XCTAssertEqual(0.475, DoseEntry(highTemp).deliveredUnits)

        let lowTemp = try restored(UnfinalizedDose(doseId: nil, tempBasalRate: 0, startTime: start, duration: .minutes(30), isHighTemp: false, automatic: true, scheduledCertainty: .certain, insulinType: .novolog))
        XCTAssertEqual(finishedAt, lowTemp.startTime)
        XCTAssertEqual(0, lowTemp.duration)
    }

    func testCancelDoesNotSubtractBolusNotDeliveredTwice() {
        var podState = PodState(address: 521580830, firmwareVersion: "2.7.0", iFirmwareVersion: "2.7.0", lotNo: 43620, lotSeq: 560313, insulinType: .novolog, podType: dashType, ltk: Data(hexadecimalString: "fedcba98765432100123456789abcdef")!, bleIdentifier: "0000-0000")
        let start = Date().addingTimeInterval(.hours(-1))
        podState.unfinalizedBolus = UnfinalizedDose(decisionId: nil, bolusAmount: 4, startTime: start, scheduledCertainty: .certain, insulinType: .novolog)
        let canceledAt = start.addingTimeInterval(.seconds(30))
        // A recovered unacknowledged cancel has already applied the remaining 1 U
        podState.unfinalizedBolus!.cancel(at: canceledAt, withRemaining: 1)

        for faultTime in [start.addingTimeInterval(.seconds(20)), start.addingTimeInterval(.seconds(40))] {
            var state = podState
            _ = state.handleCancelDosing(deliveryType: .all, bolusNotDelivered: 1, at: faultTime)
            XCTAssertEqual(3, state.unfinalizedBolus!.units, accuracy: 0.01)
        }
    }
}


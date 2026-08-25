import CoreBluetooth
import Foundation
import KlikCore

// `Sample` en `MotionSource` komen uit KlikCore. Let op: de pin stuurt ruwe
// versnelling, mét zwaartekracht — `RepPipeline` verwacht dat ook zo.

/// De Klik Pin als bron, volgens `BLE_CONTRACT.md`.
///
/// Verbinden gebeurt zodra Bluetooth aan staat, los van opnemen. `start()` zet
/// alleen de notificaties aan en opent de stroom — zo kun je naam en accu al
/// tonen voordat er iets opgenomen wordt.
final class KlikPinMotion: NSObject, ObservableObject, MotionSource {

    private static let meetservice = CBUUID(string: "0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0")
    private static let meting      = CBUUID(string: "0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F1")
    private static let accuservice = CBUUID(string: "180F")
    private static let accuniveau  = CBUUID(string: "2A19")
    private static let bewaardeID  = "klikpin.identifier"

    enum Status { case start, uit, geenToegang, nietOndersteund, zoeken, verbonden }

    @Published private(set) var status: Status = .start
    @Published private(set) var naam: String?
    @Published private(set) var accu: Int?

    private var central: CBCentralManager!
    private var pin: CBPeripheral?
    private var meetkarakteristiek: CBCharacteristic?
    private var stroom: AsyncStream<Sample>.Continuation?
    private var t0: TimeInterval?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: MotionSource

    func start() -> AsyncStream<Sample> {
        AsyncStream { continuation in
            t0 = nil
            stroom = continuation
            luister(true)
        }
    }

    func stop() {
        luister(false)
        stroom?.finish()        // de lezer krijgt de gebufferde samples nog
        stroom = nil
    }

    // MARK: Verbinden

    private func luister(_ aan: Bool) {
        guard let pin, let meetkarakteristiek else { return }
        pin.setNotifyValue(aan, for: meetkarakteristiek)
    }

    /// De pin van vorige keer proberen we *naast* het scannen, niet in plaats ervan.
    ///
    /// `connect` op een apparaat dat er niet is wacht eeuwig en meldt niets —
    /// geen time-out, geen `didFailToConnect`. Deed je dat exclusief, dan bleef de
    /// app "zoeken" tonen met een werkende pin ernaast. Scannen mag gewoon
    /// tegelijk; wie het eerst binnen is wint.
    private func zoek() {
        status = .zoeken
        if let s = UserDefaults.standard.string(forKey: Self.bewaardeID),
           let id = UUID(uuidString: s),
           let bekend = central.retrievePeripherals(withIdentifiers: [id]).first {
            verbind(bekend)
        }
        central.scanForPeripherals(withServices: [Self.meetservice])
    }

    private func verbind(_ peripheral: CBPeripheral) {
        pin = peripheral
        peripheral.delegate = self
        central.connect(peripheral)
    }
}

extension KlikPinMotion: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:      zoek()
        case .poweredOff:     status = .uit
        case .unauthorized:   status = .geenToegang
        case .unsupported:    status = .nietOndersteund
        default:              status = .start
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        central.stopScan()
        // Zijn we al met precies deze bezig? Dan die poging laten staan.
        if pin?.identifier == peripheral.identifier { return }
        // Een andere pin gevonden terwijl er nog een verbinding openstaat die
        // nergens heen gaat: die eerst opruimen.
        if let bezig = pin { central.cancelPeripheralConnection(bezig) }

        // De naam staat in de scan response, de accu in de manufacturer data.
        naam = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
        if let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
           mfg.count >= 3, mfg[0] == 0xFF, mfg[1] == 0xFF {
            accu = Int(mfg[2])
        }
        verbind(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.bewaardeID)
        naam = naam ?? peripheral.name
        status = .verbonden
        meetkarakteristiek = nil
        peripheral.discoverServices([Self.meetservice, Self.accuservice])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        // De bewaarde pin ligt blijkbaar niet in de buurt: alsnog scannen.
        pin = nil
        status = .zoeken
        central.scanForPeripherals(withServices: [Self.meetservice])
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        status = .zoeken
        meetkarakteristiek = nil
        // Blijf proberen; loopt er een opname, dan gaat die verder zodra hij terug is.
        // Ook hier weer scannen erbij: is de pin uitgevallen in plaats van weggelopen,
        // dan komt hij terug met een nieuwe verbinding en niet via deze.
        central.connect(peripheral)
        central.scanForPeripherals(withServices: [Self.meetservice])
    }
}

extension KlikPinMotion: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        for service in peripheral.services ?? [] {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        for c in service.characteristics ?? [] {
            switch c.uuid {
            case Self.meting:
                meetkarakteristiek = c
                if stroom != nil { peripheral.setNotifyValue(true, for: c) }   // na herverbinden
            case Self.accuniveau:
                peripheral.readValue(for: c)
                peripheral.setNotifyValue(true, for: c)
            default:
                break
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard let data = characteristic.value else { return }

        if characteristic.uuid == Self.accuniveau {
            accu = data.first.map(Int.init)
            return
        }
        guard characteristic.uuid == Self.meting else { return }

        // Het contract zet geen tijdstempel in de payload. We gebruiken de
        // ontvangsttijd, geen oplopende teller — dan is later te zien of er
        // pakketten zijn weggevallen.
        let nu = CFAbsoluteTimeGetCurrent()
        let begin = t0 ?? { t0 = nu; return nu }()

        if let sample = Self.decode(data, t: nu - begin) { stroom?.yield(sample) }
    }

    /// 12 bytes, 6 × int16 little-endian. `nil` bij een pakket dat niet klopt —
    /// beter niets dan onzin die er plausibel uitziet.
    static func decode(_ data: Data, t: TimeInterval) -> Sample? {
        let b = [UInt8](data)
        guard b.count == 12 else { return nil }
        func i16(_ i: Int) -> Double {
            Double(Int16(bitPattern: UInt16(b[i]) | UInt16(b[i + 1]) << 8))
        }
        return Sample(t: t,
                      ax: i16(0) / 1000, ay: i16(2) / 1000, az: i16(4) / 1000,      // milli-g → g
                      gx: i16(6) / 10,   gy: i16(8) / 10,   gz: i16(10) / 10)       // 0,1 °/s → °/s
    }
}

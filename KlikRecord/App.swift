import Charts
import KlikCore
import SwiftUI
import UIKit

@main
struct KlikRecordApp: App {
    var body: some Scene { WindowGroup { MeterView() } }
}

/// Eén punt in een van de twee grafieken.
struct Punt: Hashable {
    let t: Double
    let waarde: Double
}

// MARK: - Meten

/// Leest de pin uit, telt reps met `RepPipeline`, en schrijft desgevraagd een CSV.
///
/// De stroom loopt zodra de pin verbonden is, niet pas bij het opnemen: je wilt
/// de teller kunnen zien zonder eerst drie velden in te vullen. Opnemen zet er
/// alleen het wegschrijven bij aan.
@MainActor
final class Meter: ObservableObject {

    // Live, altijd.
    @Published private(set) var reps = 0
    @Published private(set) var richting = RepPipeline.Direction.unknown
    @Published private(set) var snelheid = 0.0
    @Published private(set) var versnelling = 0.0
    @Published private(set) var gekalibreerd = false
    @Published private(set) var laatsteRep: RepMetrics?
    @Published private(set) var romVerlies: Double?
    @Published private(set) var hz = 0.0
    @Published private(set) var acc: [Punt] = []
    @Published private(set) var vel: [Punt] = []

    // Opnemen.
    @Published var oefening = ""
    @Published var gewicht = ""
    @Published var handReps = ""
    @Published private(set) var neemtOp = false
    @Published private(set) var samples = 0
    @Published private(set) var duur = 0.0
    @Published private(set) var bestand: URL?
    @Published private(set) var fout: String?

    private var keten = RepPipeline()
    private var regels: [String] = []
    private var begonnen = Date()
    private var taak: Task<Void, Never>?
    private var ontvangen = 0
    private var laatsteT = 0.0

    /// Zoveel punten blijven er in beeld: 30 s bij tien punten per seconde.
    private let venster = 300

    var kanOpnemen: Bool { kilo != nil && Int(handReps) != nil && !slug.isEmpty }
    private var kilo: Double? { Double(gewicht.replacingOccurrences(of: ",", with: ".")) }
    private var slug: String { oefening.lowercased().filter { $0.isLetter || $0.isNumber } }

    /// Begint te luisteren. Mag al vóór de verbinding: `KlikPinMotion` zet de
    /// notificaties aan zodra de karakteristiek gevonden is.
    func observeer(_ bron: KlikPinMotion) {
        guard taak == nil else { return }
        UIApplication.shared.isIdleTimerDisabled = true   // anders slaapt het scherm
        taak = Task {
            for await s in bron.start() { verwerk(s) }
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func verwerk(_ s: Sample) {
        keten.ingest(raw: s)
        ontvangen += 1
        laatsteT = s.t

        if neemtOp {
            regels.append(String(format: "%d,%.4f,%.4f,%.4f,%.2f,%.2f,%.2f",
                                 Int((s.t * 1000).rounded()), s.ax, s.ay, s.az, s.gx, s.gy, s.gz))
        }

        // ponytail: scherm en grafiek op 10 Hz. Op 100 Hz loopt SwiftUI achter de data aan.
        guard ontvangen % 10 == 0 else { return }

        reps = keten.count
        laatsteRep = keten.reps.last
        romVerlies = keten.romDrop
        richting = keten.direction
        snelheid = keten.velocity
        versnelling = keten.verticalAcceleration
        gekalibreerd = keten.isCalibrated
        hz = s.t > 0 ? Double(ontvangen) / s.t : 0

        acc.append(Punt(t: s.t, waarde: keten.verticalAcceleration))
        vel.append(Punt(t: s.t, waarde: keten.velocity))
        if acc.count > venster { acc.removeFirst(); vel.removeFirst() }

        if neemtOp {
            samples = regels.count - 1
            duur = s.t
        }
    }

    /// Zelfde als de `R` op de seriële poort: alles opnieuw, inclusief kalibratie.
    func nulstellen() {
        keten = RepPipeline()
        reps = 0; richting = .unknown; snelheid = 0; versnelling = 0; gekalibreerd = false
        acc = []; vel = []; laatsteRep = nil; romVerlies = nil
    }

    func startOpname() {
        regels = ["t_ms,ax,ay,az,gx,gy,gz"]
        samples = 0; duur = 0; bestand = nil; fout = nil
        begonnen = Date()
        neemtOp = true
    }

    func stopOpname() {
        neemtOp = false
        samples = regels.count - 1
        schrijf()
    }

    private func schrijf() {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd'T'HH-mm"
        let kg = kilo.map { $0 == $0.rounded() ? String(Int($0)) : String(format: "%.1f", $0) } ?? "0"
        let naam = "\(df.string(from: begonnen))_\(slug)_\(kg)kg_\(Int(handReps) ?? 0)reps.csv"
        let url = URL.documentsDirectory.appending(path: naam)
        do {
            try (regels.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
            bestand = url
        } catch {
            fout = error.localizedDescription
        }
    }
}

// MARK: - Scherm

struct MeterView: View {

    @StateObject private var pin = KlikPinMotion()
    @StateObject private var meter = Meter()

    var body: some View {
        NavigationStack {
            Form {
                Section("Pin") { pinRegel }
                Section("Tellen") { teller }
                Section("Bereik") { bereik }
                Section("Signaal") { grafieken }
                Section("Opnemen") { opname }

                if let bestand = meter.bestand {
                    Section("Klaar") {
                        Text(bestand.lastPathComponent).font(.footnote.monospaced())
                        ShareLink(item: bestand) { Label("Deel CSV", systemImage: "square.and.arrow.up") }
                    }
                }
                if let fout = meter.fout {
                    Section("Fout") { Text(fout).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Klik")
            .task { meter.observeer(pin) }
        }
    }

    @ViewBuilder private var pinRegel: some View {
        switch pin.status {
        case .verbonden:
            LabeledContent(pin.naam ?? "Klik Pin", value: pin.accu.map { "\($0)%" } ?? "—")
        case .zoeken, .start:
            HStack { ProgressView(); Text("Zoeken naar Klik Pin…") }
        case .uit:
            Text("Bluetooth staat uit")
        case .geenToegang:
            Text("Geen Bluetooth-toegang — zet dit aan in Instellingen")
        case .nietOndersteund:
            Text("Geen Bluetooth — dit werkt niet in de simulator")
        }
    }

    /// Tot de keten gekalibreerd is telt hij niets. Dat moet je zien, anders sta
    /// je te wachten op een teller die nooit gaat lopen.
    @ViewBuilder private var teller: some View {
        if meter.gekalibreerd {
            HStack {
                Text("\(meter.reps)")
                    .font(.system(size: 64, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                Spacer()
                VStack(alignment: .trailing) {
                    Text(pijl).font(.title3.weight(.medium)).foregroundStyle(pijlKleur)
                    Text(String(format: "%+.3f", meter.snelheid))
                        .font(.footnote.monospaced()).foregroundStyle(.secondary)
                }
            }
            .animation(.snappy, value: meter.reps)
            Button("Nulstellen", role: .destructive) { meter.nulstellen() }
        } else {
            HStack {
                ProgressView()
                Text("Houd de pin stil — kalibreren").foregroundStyle(.secondary)
            }
        }
    }

    private var pijl: String {
        switch meter.richting {
        case .up: return "↑ omhoog"
        case .down: return "↓ omlaag"
        case .unknown: return "—"
        }
    }

    private var pijlKleur: Color {
        switch meter.richting {
        case .up: return .green
        case .down: return .orange
        case .unknown: return .secondary
        }
    }

    /// ROM komt uit twee keer integreren over één halve slag. Heen en terug
    /// horen gelijk te zijn; schelen ze veel, dan meet je drift en geen afstand.
    /// Daarom staat dat getal ernaast en niet in een logbestand.
    @ViewBuilder private var bereik: some View {
        if let rep = meter.laatsteRep {
            LabeledContent("ROM laatste rep", value: String(format: "%.0f cm", rep.rom))
                .monospacedDigit()
            LabeledContent("heen / terug",
                           value: String(format: "%.0f / %.0f cm", rep.firstDistance, rep.secondDistance))
                .monospacedDigit()
            LabeledContent("verschil") {
                Text(String(format: "%.0f%%", rep.asymmetry * 100))
                    .monospacedDigit()
                    .foregroundStyle(rep.asymmetry > 0.2 ? .red : .secondary)
            }
            if rep.asymmetry > 0.2 {
                Text("Heen en terug schelen te veel — dit getal is drift, geen afstand.")
                    .font(.footnote).foregroundStyle(.red)
            }
            if let verlies = meter.romVerlies {
                LabeledContent("ROM-verlies", value: String(format: "%+.0f%%", -verlies * 100))
                    .monospacedDigit()
            }
        } else {
            Text("Nog geen rep").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var grafieken: some View {
        if meter.acc.isEmpty {
            Text("Nog geen data").foregroundStyle(.secondary)
        } else {
            grafiek("verticale versnelling — m/s²", meter.acc, .blue)
            // Geen m/s: alleen het teken van deze curve is betekenisvol.
            grafiek("snelheidsproxy — teken is wat telt", meter.vel, .orange)
            LabeledContent("Frequentie", value: String(format: "%.0f Hz", meter.hz))
                .monospacedDigit()
        }
    }

    private func grafiek(_ titel: String, _ punten: [Punt], _ kleur: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(titel).font(.caption).foregroundStyle(.secondary)
            Chart(punten, id: \.self) { p in
                LineMark(x: .value("s", p.t), y: .value("", p.waarde))
                    .foregroundStyle(kleur)
            }
            .chartXAxis(.hidden)
            .frame(height: 110)
        }
        .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
    }

    @ViewBuilder private var opname: some View {
        if meter.neemtOp {
            LabeledContent("Tijd", value: String(format: "%.1f s", meter.duur)).monospacedDigit()
            LabeledContent("Samples", value: "\(meter.samples)").monospacedDigit()
            Button("Stop opname", role: .destructive) { meter.stopOpname() }
        } else {
            TextField("Oefening", text: $meter.oefening).textInputAutocapitalization(.never)
            TextField("Gewicht (kg)", text: $meter.gewicht).keyboardType(.decimalPad)
            TextField("Reps (zelf geteld)", text: $meter.handReps).keyboardType(.numberPad)
            Button("Start opname") { meter.startOpname() }
                .disabled(pin.status != .verbonden || !meter.kanOpnemen)
        }
    }
}

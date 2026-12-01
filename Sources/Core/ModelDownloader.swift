import ActivityKit
import Foundation
import UIKit

/// Download model GGUF dengan segmen paralel ala download manager
/// (mirip MDM): satu file dipecah menjadi N segmen yang diunduh
/// bersamaan lewat HTTP Range, lalu digabung. Jumlah segmen per file
/// dibaca dari UserDefaults `llamachat.downloadConnections` (1...60,
/// default 8) saat download dimulai. Maksimal 2 file mengunduh
/// bersamaan; sisanya antre.
///
/// Satu-satunya network call di app ini, dan hanya jalan kalau pengguna
/// menekan Unduh di Model Manager / Katalog dengan URL yang mereka
/// pilih sendiri (brief: download hanya dari inisiatif eksplisit
/// pengguna).
///
/// Desain resume per byte: setiap segmen diunduh dengan
/// `URLSessionDataTask` sendiri, dan setiap byte yang diterima
/// LANGSUNG ditambahkan ke file part segmen itu
/// (`Application Support/DownloadParts/<file>/part-N.bin`) beserta
/// hitungan `received` yang dicatat di `state.json`. Jeda, gagal,
/// atau app tertutup TIDAK menghilangkan byte yang sudah diterima —
/// Lanjutkan meminta `Range` dari byte terakhir yang tersimpan,
/// bukan dari awal segmen.
///
/// Arsitektur sesi (penting, hasil perbandingan dengan MDM):
/// SETIAP segmen punya `URLSession` sendiri dengan delegate queue
/// bawaan (konkuren), persis seperti `DownloadEngine` MDM yang
/// terbukti mencapai 5+ MB/dtk di jaringan/server yang sama.
/// Desain sebelumnya — satu sesi untuk semua segmen dengan antrean
/// delegate serial di atas satu antrean serial — mentok di
/// ~200 KB/dtk di kondisi yang sama (8 maupun 60 koneksi),
/// sementara MDM di 60 koneksi mencapai 1,1–5,2 MB/dtk. Satu sesi
/// memultipleks semua task lewat sedikit koneksi (HTTP/2) dan
/// antrean serial membuat byte dari 60 segmen antre satu per satu.
/// Dengan sesi per segmen, byte setiap segmen ditulis paralel oleh
/// delegate-nya sendiri; manager hanya menerima hitungan byte lewat
/// hop asinkron ke `workQueue`, jadi pembukuan tidak pernah
/// menghambat aliran byte. Akuntansi byte tetap eksak: hitungan
/// final per segmen ditetapkan oleh callback selesai worker
/// (setelah semua hop progresnya), dan Lanjutkan tidak dimulai
/// sebelum semua worker lama selesai melapor.
///
/// Latar belakang: sesi foreground tidak bertahan melewati suspensi
/// proses, jadi saat app pindah ke background, download yang aktif
/// di-jeda otomatis (byte tersimpan) dan dilanjutkan otomatis saat
/// app kembali ke foreground; assertion background memberi jendela
/// ekstra. Saat app diluncurkan ulang, download yang belum selesai
/// dipulihkan sebagai terjeda dari state.json dan bisa dilanjutkan
/// manual.
///
/// Kalau server tidak mendukung Range (status 200, bukan 206),
/// manager otomatis jatuh ke satu download utuh tanpa segmen. File
/// tujuan yang sudah ada TIDAK ditimpa: pengguna harus menghapus
/// dulu di Model Manager.
public final class ModelDownloadManager: ObservableObject {

    public static let shared = ModelDownloadManager()

    public enum ItemState: Equatable, Sendable {
        case queued
        case probing
        case downloading
        case paused
        case verifying
        case finished
        case failed
    }

    public struct DownloadItem: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let url: URL
        public let fileName: String
        public var state: ItemState
        public var progress: Double
        public var receivedBytes: Int64
        public var totalBytes: Int64
        public var speedBytesPerSec: Double
        public var segmentsDone: Int
        public var segmentCount: Int
        /// Segmen yang sedang dikerjakan worker yang masih hidup.
        public var activeSegments: Int
        /// Fraksi terisi per segmen (0...1), seurutan dengan segmen.
        /// Segmen selesai = 1, sisanya = byte tersimpan / panjang segmen.
        /// Dipakai strip progres per segmen di UI.
        public var segmentFractions: [Double]
        public var errorMessage: String?
    }

    /// Satu baris diagnosis kecepatan per segmen (panel diagnosis
    /// sementara di Model Manager): kecepatan tiap segmen, protokol
    /// HTTP yang benar-benar ternegosiasi (h2 / http/1.1), status
    /// HTTP, TTFB, dan hitungan retry/error. Dipakai untuk mencari
    /// tahu kenapa agregatnya kalah dari MDM pada kondisi yang sama.
    public struct SegmentDiagnostic: Identifiable, Equatable, Sendable {
        public let id: Int
        public let isRunning: Bool
        public let isCompleted: Bool
        public let receivedBytes: Int64
        public let expectedBytes: Int64
        public let speedBytesPerSec: Double
        public let statusCode: Int?
        public let networkProtocol: String?
        public let timeToFirstByteMs: Int?
        public let retryCount: Int
        public let errorCount: Int
    }

    @Published public private(set) var downloads: [DownloadItem] = []

    /// Diagnosis per segmen, kunci: id download. Diperbarui bersama
    /// `downloads` di `publish()`; hanya berisi download yang sedang
    /// berjalan, memeriksa, atau terjeda.
    @Published public private(set) var segmentDiagnostics: [UUID: [SegmentDiagnostic]] = [:]

    /// Status Live Activity untuk diagnosis di UI (Model Manager):
    /// "Aktif", "Nonaktif", atau "Gagal: <pesan sistem>". Kegagalan
    /// request ditelan di jalur download, tapi ditampilkan di sini
    /// supaya penyebab Dynamic Island tidak muncul bisa dibaca.
    @Published public private(set) var liveActivityStatus: String = "Nonaktif"

    /// Dipanggil di main thread setelah satu download selesai dan file
    /// sudah terverifikasi di Models/. Dipakai Model Manager untuk
    /// me-refresh daftar model.
    public var onFinished: (() -> Void)?

    public static let maxConcurrentDownloads = 2
    public static let maxConnections = 60
    private static let minSegmentBytes: Int64 = 1_048_576
    private static let stateFileName = "state.json"
    /// User-Agent ala browser, sama seperti MDM: sebagian CDN
    /// melayani UA browser lebih baik daripada UA bawaan CFNetwork.
    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15"

    private struct Segment: Codable {
        var start: Int64
        var end: Int64
        var completed: Bool
        /// Byte yang sudah tersimpan di file part segmen ini. Punya
        /// nilai default supaya `state.json` dari build lama (tanpa
        /// kolom ini) tetap bisa dibaca — segmennya dianggap mulai
        /// dari nol.
        var received: Int64 = 0
    }

    private struct DownloadRecord: Codable {
        var id: UUID
        var urlString: String
        var fileName: String
        var expectedSize: Int64?
        var totalBytes: Int64
        var rangesSupported: Bool
        var segments: [Segment]
    }

    private struct Runtime {
        var state: ItemState
        /// Worker segmen yang hidup, per indeks segmen.
        var workers: [Int: SegmentWorker] = [:]
        /// Jumlah percobaan ulang per segmen (kunci: indeks segmen).
        /// Satu segmen yang error koneksi dicoba lagi sampai batas ini
        /// sebelum seluruh download dinyatakan gagal. Byte yang sudah
        /// tersimpan tidak pernah diunduh ulang.
        var retryCounts: [Int: Int] = [:]
        /// Laporan upaya terakhir per segmen (kunci: indeks segmen).
        var reports: [Int: SegmentAttemptReport] = [:]
        /// Jumlah kegagalan per segmen pada run ini.
        var errorCounts: [Int: Int] = [:]
        /// Sampel byte/waktu per segmen untuk kecepatan diagnosis
        /// (jendela >= 1 detik) dan kecepatan terakhir per segmen.
        var diagSamples: [Int: (bytes: Int64, at: Date)] = [:]
        var diagSpeeds: [Int: Double] = [:]
        /// Lanjutkan diminta selagi worker lama belum selesai
        /// melapor (mis. tepat setelah Jeda): dijalankan begitu
        /// semua worker sudah settle.
        var resumePending: Bool = false
        /// Batal diminta selagi worker masih hidup: penghapusan
        /// catatan + direktori part ditunda sampai semua worker
        /// selesai melapor.
        var removePending: Bool = false
        var errorMessage: String?
        var lastSampleAt: Date = Date()
        var lastSampleBytes: Int64 = 0
        var speedBytesPerSec: Double = 0
        var lastPersistAt: Date = Date.distantPast
    }

    /// Satu segmen yang gagal (timeout, koneksi putus) dicoba lagi
    /// sebanyak ini sebelum download dinyatakan gagal. Segmen yang
    /// sudah selesai tidak pernah diulang.
    private static let maxSegmentRetries = 3

    private let workQueue = DispatchQueue(label: "com.bangmujer.llamachat.downloads")
    private var records: [UUID: DownloadRecord] = [:]
    private var runtimes: [UUID: Runtime] = [:]
    private var order: [UUID] = []
    private var lastPublishAt = Date.distantPast

    /// Download yang gagal selagi app di background, untuk
    /// dilanjutkan otomatis saat kembali ke foreground. Jeda manual
    /// pengguna TIDAK pernah masuk ke sini. (Dulu: jeda otomatis
    /// saat background — tidak berlaku lagi sejak download jalan di
    /// sesi background dan diteruskan daemon sistem.)
    private var autoPausedIDs: Set<UUID> = []
    /// True sejak didEnterBackground sampai willEnterForeground.
    /// Dipakai failItem: download yang gagal selagi background ikut
    /// ditandai untuk lanjut otomatis.
    private var isInBackground = false
    private var lastDownloadsActiveFlag = false

    // MARK: - Live Activity (Dynamic Island)

    /// Satu activity aktif dalam satu waktu: download yang sedang
    /// berjalan (atau terjeda). Semua akses dari `workQueue`, sama
    /// seperti state download lainnya.
    private var liveActivity: Activity<DownloadActivityAttributes>?
    /// Sudah pernah memeriksa activity yang masih hidup dari
    /// peluncuran sebelumnya (adopsi, supaya tidak duplikat).
    private var liveActivityAdopted = false
    private var lastLiveActivityUpdate = Date.distantPast
    private var lastLiveActivityProgress = -1.0
    private var lastLiveActivityState: ItemState?

    private init() {
        // Sambungkan sesi download background SEGERA di setiap
        // peluncuran (termasuk saat sistem membangunkan app untuk
        // event sesi): tanpa ini, tugas baru setelah kill gagal
        // -997 massal (pola yang terbukti di MDM, 1 Des 2026).
        BackgroundDownloadSession.ensureSession()
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: nil
        ) { [weak self] _ in
            self?.workQueue.async { self?.enterBackground() }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil, queue: nil
        ) { [weak self] _ in
            self?.workQueue.async { self?.enterForeground() }
        }
        workQueue.async { [weak self] in
            guard let self else { return }
            // Pulihkan download yang belum selesai sebagai terjeda
            // dari state.json. Tugas background dari proses
            // sebelumnya (app dibunuh saat download jalan) tidak
            // diadopsi: router bersama membatalkan callback yatimnya,
            // dan Lanjutkan memulai lagi dari byte terakhir.
            self.restoreInterruptedDownloads()
            self.publish()
        }
    }

    // MARK: - Aksi pengguna

    public func startDownload(url: URL, fileName: String, expectedSizeBytes: Int64?) {
        BackgroundSupport.ensureNotificationAuthorization()
        workQueue.async { [weak self] in
            guard let self else { return }
            let cleanName = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
            let failMessage: String?
            if url.scheme?.lowercased() != "https" {
                failMessage = "URL harus https."
            } else if cleanName.isEmpty || !cleanName.lowercased().hasSuffix(".gguf") {
                failMessage = "Nama file harus berakhiran .gguf."
            } else if cleanName.contains("/") || cleanName.contains("..") {
                failMessage = "Nama file tidak valid."
            } else if self.records.values.contains(where: { $0.fileName.lowercased() == cleanName.lowercased() }) {
                failMessage = "File \(cleanName) sedang diunduh atau terjeda."
            } else if self.destinationExists(named: cleanName) {
                failMessage = "File \(cleanName) sudah ada. Hapus dulu di daftar model."
            } else {
                failMessage = nil
            }
            if let failMessage {
                let id = UUID()
                self.records[id] = DownloadRecord(
                    id: id, urlString: url.absoluteString, fileName: cleanName,
                    expectedSize: expectedSizeBytes, totalBytes: 0,
                    rangesSupported: false, segments: []
                )
                self.runtimes[id] = Runtime(state: .failed, errorMessage: failMessage)
                self.order.append(id)
                self.publish()
                return
            }
            let id = UUID()
            self.records[id] = DownloadRecord(
                id: id, urlString: url.absoluteString, fileName: cleanName,
                expectedSize: expectedSizeBytes, totalBytes: expectedSizeBytes ?? 0,
                rangesSupported: false, segments: []
            )
            self.runtimes[id] = Runtime(state: .probing)
            self.order.append(id)
            self.publish()
            self.probe(url: url, id: id)
        }
    }

    public func pauseDownload(id: UUID) {
        workQueue.async { [weak self] in
            guard let self, var runtime = self.runtimes[id], self.records[id] != nil else { return }
            guard runtime.state == .downloading || runtime.state == .queued || runtime.state == .probing else { return }
            // Batalkan worker yang hidup. Byte yang sudah diterima TIDAK
            // hilang: semuanya sudah ditambahkan ke file part dan
            // hitungan finalnya ditetapkan callback selesai worker.
            self.cancelWorkers(for: id, runtime: &runtime)
            runtime.state = .paused
            runtime.errorMessage = nil
            self.runtimes[id] = runtime
            self.persistRecord(id: id)
            self.publish()
            self.startNextQueued()
        }
    }

    public func resumeDownload(id: UUID) {
        BackgroundSupport.ensureNotificationAuthorization()
        workQueue.async { [weak self] in
            self?.resumeOnQueue(id: id, allowedStates: [.paused, .failed])
        }
    }

    /// Inti resume, di `workQueue`. Dipakai tombol Lanjutkan dan
    /// lanjut-otomatis saat kembali dari background.
    private func resumeOnQueue(id: UUID, allowedStates: [ItemState]) {
        guard var runtime = runtimes[id], let record = records[id],
              allowedStates.contains(runtime.state)
        else { return }
        // Worker lama masih hidup (baru saja dijeda/dibatalkan):
        // jangan mulai worker baru untuk segmen yang sama sebelum
        // mereka selesai melapor — settle nanti menjalankan resume
        // yang tertunda ini.
        if !runtime.workers.isEmpty {
            runtime.resumePending = true
            runtimes[id] = runtime
            return
        }
        runtime.errorMessage = nil
        if record.segments.isEmpty {
            runtime.state = .probing
            runtimes[id] = runtime
            publish()
            if let url = URL(string: record.urlString) {
                probe(url: url, id: id)
            }
            return
        }
        runtime.state = activeDownloadCount() < Self.maxConcurrentDownloads ? .downloading : .queued
        runtimes[id] = runtime
        publish()
        if runtime.state == .downloading {
            startSegmentTasks(id: id)
        }
    }

    // MARK: - Jeda/lanjut otomatis latar belakang

    /// App pindah ke background: download TIDAK dijeda lagi — sesi
    /// background meneruskannya lewat daemon sistem, dan Live
    /// Activity menampilkan progresnya. Yang tersisa hanya penanda,
    /// supaya kegagalan selagi background tetap dilanjutkan
    /// otomatis di `enterForeground`.
    private func enterBackground() {
        isInBackground = true
    }

    private func enterForeground() {
        isInBackground = false
        let ids = order.filter { autoPausedIDs.contains($0) }
        autoPausedIDs.removeAll()
        for id in ids {
            resumeOnQueue(id: id, allowedStates: [.paused, .failed])
        }
    }

    public func cancelDownload(id: UUID) {
        workQueue.async { [weak self] in
            guard let self, var runtime = self.runtimes[id], self.records[id] != nil else { return }
            if runtime.workers.isEmpty {
                self.removeDownload(id: id)
                return
            }
            // Worker masih hidup: tandai penghapusan, batalkan worker,
            // hapus catatan begitu semua worker selesai melapor.
            runtime.removePending = true
            self.runtimes[id] = runtime
            self.cancelWorkers(for: id, runtime: &runtime)
            self.autoPausedIDs.remove(id)
            self.publish()
        }
    }

    private func removeDownload(id: UUID) {
        if let record = records[id] {
            try? FileManager.default.removeItem(at: partsDirectory(for: record))
        }
        records.removeValue(forKey: id)
        runtimes.removeValue(forKey: id)
        autoPausedIDs.remove(id)
        order.removeAll { $0 == id }
        publish()
        startNextQueued()
    }

    // MARK: - Probe + segmen

    private func probe(url: URL, id: UUID) {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let task = URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
            guard let self else { return }
            self.workQueue.async {
                guard var runtime = self.runtimes[id], let record = self.records[id] else { return }
                guard runtime.state == .probing else { return }
                if let error {
                    runtime.state = .failed
                    let nsError = error as NSError
                    runtime.errorMessage = "Gagal memeriksa file: \(error.localizedDescription) (kode \(nsError.code), \(nsError.domain), host: \(url.host ?? "-"))"
                    self.runtimes[id] = runtime
                    self.publish()
                    return
                }
                guard let http = response as? HTTPURLResponse else {
                    runtime.state = .failed
                    runtime.errorMessage = "Server tidak merespons dengan benar."
                    self.runtimes[id] = runtime
                    self.publish()
                    return
                }
                var updated = record
                if http.statusCode == 206, let total = Self.totalBytes(from: http) {
                    updated.rangesSupported = true
                    updated.totalBytes = total
                    updated.segments = Self.makeSegments(totalBytes: total, count: self.connectionCount())
                } else if http.statusCode == 200 {
                    updated.rangesSupported = false
                    let length = http.expectedContentLength
                    if length > 0 {
                        updated.totalBytes = length
                    }
                    updated.segments = [Segment(start: 0, end: -1, completed: false, received: 0)]
                } else {
                    runtime.state = .failed
                    runtime.errorMessage = "Server menolak download (HTTP \(http.statusCode))."
                    self.runtimes[id] = runtime
                    self.publish()
                    return
                }
                self.records[id] = updated
                self.persistRecord(id: id)
                runtime.state = self.activeDownloadCount() < Self.maxConcurrentDownloads ? .downloading : .queued
                self.runtimes[id] = runtime
                self.publish()
                if runtime.state == .downloading {
                    self.startSegmentTasks(id: id)
                }
            }
        }
        task.resume()
    }

    private static func totalBytes(from response: HTTPURLResponse) -> Int64? {
        for (key, value) in response.allHeaderFields {
            guard let keyString = key as? String, keyString.lowercased() == "content-range",
                  let rangeString = value as? String
            else { continue }
            let parts = rangeString.split(separator: "/")
            guard parts.count == 2, let total = Int64(parts[1]) else { return nil }
            return total > 0 ? total : nil
        }
        return nil
    }

    private static func makeSegments(totalBytes: Int64, count requested: Int) -> [Segment] {
        let bySize = max(1, Int(totalBytes / minSegmentBytes))
        let count = max(1, min(requested, bySize))
        guard count > 1 else {
            return [Segment(start: 0, end: totalBytes - 1, completed: false, received: 0)]
        }
        let base = totalBytes / Int64(count)
        var segments: [Segment] = []
        for index in 0..<count {
            let start = Int64(index) * base
            let end = index == count - 1 ? totalBytes - 1 : start + base - 1
            segments.append(Segment(start: start, end: end, completed: false, received: 0))
        }
        return segments
    }

    private func connectionCount() -> Int {
        let saved = UserDefaults.standard.integer(forKey: "llamachat.downloadConnections")
        let value = saved == 0 ? 8 : saved
        return min(Self.maxConnections, max(1, value))
    }

    /// Panjang segmen yang dipakai untuk progres/penyelesaian: untuk
    /// segmen utuh tanpa Range (end = -1) pakai total file bila
    /// diketahui, kalau tidak pakai byte yang sudah tersimpan.
    private static func segmentLength(_ segment: Segment, totalBytes: Int64) -> Int64 {
        if segment.end >= segment.start { return segment.end - segment.start + 1 }
        if totalBytes > 0 { return totalBytes }
        return segment.received
    }

    private func startSegmentTasks(id: UUID) {
        guard var runtime = runtimes[id], var record = records[id] else { return }
        runtime.state = .downloading
        runtime.retryCounts.removeAll()
        runtime.reports.removeAll()
        runtime.errorCounts.removeAll()
        runtime.diagSamples.removeAll()
        runtime.diagSpeeds.removeAll()
        var changed = false
        for (index, segment) in record.segments.enumerated() where !segment.completed {
            guard runtime.workers[index] == nil else { continue }
            let length = Self.segmentLength(segment, totalBytes: record.totalBytes)
            if length > 0, segment.received >= length {
                // Sudah lengkap dari upaya sebelumnya (mis. app
                // tertutup tepat setelah byte terakhir masuk).
                record.segments[index].completed = true
                changed = true
                continue
            }
            guard let worker = makeSegmentWorker(id: id, index: index, record: record) else { continue }
            runtime.workers[index] = worker
            worker.start()
        }
        if changed {
            records[id] = record
            persistRecord(id: id)
        }
        runtimes[id] = runtime
        if record.segments.allSatisfy({ $0.completed }) {
            runtime.state = .verifying
            runtimes[id] = runtime
            publish()
            mergeParts(id: id)
        }
    }

    /// Buat worker segmen. `Range` dimulai dari byte terakhir yang
    /// sudah tersimpan di file part — bukan dari awal segmen —
    /// supaya Jeda/Lanjutkan tidak mengunduh ulang byte yang sama.
    private func makeSegmentWorker(id: UUID, index: Int, record: DownloadRecord) -> SegmentWorker? {
        guard let url = URL(string: record.urlString),
              record.segments.indices.contains(index)
        else { return nil }
        let segment = record.segments[index]
        let range: (start: Int64, end: Int64)? = record.rangesSupported
            ? (segment.start, segment.end)
            : nil
        let worker = SegmentWorker(
            url: url,
            partURL: partURL(for: record, index: index),
            startingReceived: segment.received,
            range: range,
            downloadID: id,
            segmentIndex: index
        )
        worker.onProgress = { [weak self] bytes in
            self?.workQueue.async { self?.addProgress(id: id, index: index, bytes: bytes) }
        }
        worker.onFinished = { [weak self] outcome in
            self?.workQueue.async { self?.segmentFinished(id: id, index: index, outcome: outcome) }
        }
        return worker
    }

    /// Hop progres dari worker: tambah hitungan byte tersimpan
    /// (hanya tampilan + persist berkala). Hitungan final yang
    /// mengikat ditetapkan callback selesai worker.
    private func addProgress(id: UUID, index: Int, bytes: Int64) {
        guard var record = records[id],
              record.segments.indices.contains(index),
              !record.segments[index].completed
        else { return }
        record.segments[index].received += bytes
        records[id] = record
        persistThrottled(id: id)
        publishThrottled()
    }

    /// Worker selesai melapor. Ini satu-satunya tempat hitungan final
    /// segmen ditetapkan dan worker dihapus dari peta — semua hop
    /// progres worker itu sudah dieksekusi sebelumnya (antrean
    /// serial), jadi penetapan absolut di sini tidak pernah
    /// menimpa byte yang belum tercatat.
    private func segmentFinished(id: UUID, index: Int, outcome: SegmentWorker.Outcome) {
        guard var runtime = runtimes[id], var record = records[id] else { return }
        // Simpan laporan upaya worker yang baru selesai (protokol
        // HTTP, status, TTFB) untuk diagnosis — sebelum worker
        // dihapus dari peta.
        if let report = runtime.workers[index]?.lastAttemptReport {
            runtime.reports[index] = report
        }
        // Hapus worker dari peta DULU, sebelum guard indeks: setelah
        // konversi file utuh, completion worker lama (indeks yang
        // sudah tidak ada) tetap harus settle, kalau tidak peta
        // tidak pernah kosong dan resume/Batal yang tertunda macet.
        runtime.workers.removeValue(forKey: index)
        guard record.segments.indices.contains(index) else {
            runtimes[id] = runtime
            checkSettled(id: id)
            return
        }

        switch outcome {
        case .cancelled:
            // Dibatalkan oleh Jeda/Batal/gagal lain: state sudah
            // diatur pemanggil pembatalan. Hanya settle.
            break
        case .rangeIgnored:
            // Server mengabaikan Range dan mengirim file utuh. Hanya
            // berlaku selagi download masih berjalan; kalau sudah
            // dijeda, abaikan dan settle seperti pembatalan.
            if runtime.state == .downloading {
                runtimes[id] = runtime
                convertToWholeFile(id: id)
                checkSettled(id: id)
                return
            }
        case .completed(let received):
            record.segments[index].received = received
            let length = Self.segmentLength(record.segments[index], totalBytes: record.totalBytes)
            if length <= 0 || received >= length {
                record.segments[index].completed = true
            }
            records[id] = record
            persistRecord(id: id)
            if runtime.state == .downloading, record.segments.allSatisfy({ $0.completed }) {
                runtime.state = .verifying
                runtimes[id] = runtime
                publish()
                mergeParts(id: id)
                checkSettled(id: id)
                return
            }
            publish()
        case .failed(let error):
            runtime.errorCounts[index, default: 0] += 1
            if runtime.state == .downloading {
                runtimes[id] = runtime
                attemptRetryOrFail(
                    id: id, index: index,
                    message: "Download gagal: \(error.localizedDescription)"
                )
                checkSettled(id: id)
                return
            }
        }

        runtimes[id] = runtime
        checkSettled(id: id)
    }

    /// Setelah worker terakhir settle: jalankan penghapusan yang
    /// tertunda (Batal) atau resume yang tertunda (Lanjutkan yang
    /// datang selagi worker lama belum selesai).
    private func checkSettled(id: UUID) {
        guard let runtime = runtimes[id], runtime.workers.isEmpty else { return }
        if runtime.removePending {
            removeDownload(id: id)
            return
        }
        if runtime.resumePending {
            var updated = runtime
            updated.resumePending = false
            runtimes[id] = updated
            resumeOnQueue(id: id, allowedStates: [.paused, .failed])
        }
    }

    /// Satu segmen gagal/terpotong: coba lagi dari byte terakhir yang
    /// tersimpan (bukan dari awal segmen), sampai batas retry. Segmen
    /// lain yang berjalan tidak dibatalkan; segmen yang sudah selesai
    /// tetap tersimpan. Baru kalau retry habis, download dinyatakan
    /// gagal dan pengguna bisa Lanjutkan manual.
    private func attemptRetryOrFail(id: UUID, index: Int, message: String) {
        guard var runtime = runtimes[id], let record = records[id],
              record.segments.indices.contains(index),
              !record.segments[index].completed,
              runtime.state == .downloading
        else { return }
        let attempts = runtime.retryCounts[index, default: 0]
        if attempts < Self.maxSegmentRetries {
            runtime.retryCounts[index] = attempts + 1
            runtimes[id] = runtime
            if let worker = makeSegmentWorker(id: id, index: index, record: record) {
                runtime.workers[index] = worker
                runtimes[id] = runtime
                worker.start()
            }
            publish()
            return
        }
        failItem(
            id: id,
            message: message + " Segmen yang sudah selesai tersimpan — tekan Lanjutkan untuk mencoba lagi."
        )
    }

    private func failItem(id: UUID, message: String) {
        guard var runtime = runtimes[id] else { return }
        cancelWorkers(for: id, runtime: &runtime)
        runtime.state = .failed
        runtime.errorMessage = message
        // Gagal selagi app di background (mis. jaringan putus saat
        // download jalan di sesi background): tandai untuk lanjut
        // otomatis saat kembali ke foreground, seperti jeda.
        if isInBackground {
            autoPausedIDs.insert(id)
        }
        runtimes[id] = runtime
        persistRecord(id: id)
        publish()
        startNextQueued()
    }

    /// Server mengabaikan Range: ubah catatan menjadi satu segmen
    /// utuh dan mulai worker baru untuk file lengkap. File part lama
    /// (berisi potongan Range) dihapus; worker lain dibatalkan —
    /// tulis telat mereka (bila ada) jatuh ke inode yang sudah
    /// terhapus, jadi tidak mengotori file part yang baru.
    private func convertToWholeFile(id: UUID) {
        guard var record = records[id], var runtime = runtimes[id] else { return }
        cancelWorkers(for: id, runtime: &runtime)
        try? FileManager.default.removeItem(at: partsDirectory(for: record))
        record.rangesSupported = false
        record.segments = [Segment(start: 0, end: -1, completed: false, received: 0)]
        records[id] = record
        runtimes[id] = runtime
        persistRecord(id: id)
        if let worker = makeSegmentWorker(id: id, index: 0, record: record) {
            runtime.workers[0] = worker
            runtimes[id] = runtime
            worker.start()
        }
        publish()
    }

    private func startNextQueued() {
        guard activeDownloadCount() < Self.maxConcurrentDownloads else { return }
        guard let id = order.first(where: { runtimes[$0]?.state == .queued }),
              var runtime = runtimes[id], records[id] != nil else { return }
        runtime.state = .downloading
        runtimes[id] = runtime
        publish()
        startSegmentTasks(id: id)
    }

    private func activeDownloadCount() -> Int {
        runtimes.values.filter { $0.state == .downloading || $0.state == .probing || $0.state == .verifying }.count
    }

    /// Batalkan worker yang hidup. Peta worker TIDAK dikosongkan di
    /// sini: entri dihapus oleh callback selesai masing-masing worker,
    /// supaya tidak ada worker baru untuk segmen yang sama sebelum
    /// worker lama benar-benar berhenti.
    private func cancelWorkers(for id: UUID, runtime: inout Runtime) {
        for worker in runtime.workers.values {
            worker.cancel()
        }
    }

    // MARK: - File part + state

    private func partsRootDirectory() -> URL {
        if let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let dir = base.appendingPathComponent("DownloadParts", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let dir = caches.appendingPathComponent("DownloadParts", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        return URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("DownloadParts", isDirectory: true)
    }

    private func partsDirectory(for record: DownloadRecord) -> URL {
        partsRootDirectory().appendingPathComponent(record.fileName, isDirectory: true)
    }

    private func partURL(for record: DownloadRecord, index: Int) -> URL {
        partsDirectory(for: record).appendingPathComponent("part-\(index).bin")
    }

    private func persistRecord(id: UUID) {
        guard let record = records[id], !record.segments.isEmpty else { return }
        do {
            let dir = partsDirectory(for: record)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(record)
            try data.write(to: dir.appendingPathComponent(Self.stateFileName), options: .atomic)
        } catch {
            // Kegagalan mencatat state tidak membatalkan download; byte
            // yang sudah tersimpan tetap ada sebagai file part.
        }
    }

    private func persistThrottled(id: UUID) {
        guard var runtime = runtimes[id] else { return }
        let now = Date()
        guard now.timeIntervalSince(runtime.lastPersistAt) >= 1 else { return }
        runtime.lastPersistAt = now
        runtimes[id] = runtime
        persistRecord(id: id)
    }

    private func restoreInterruptedDownloads() {
        let parent = partsRootDirectory()
        guard let subdirs = try? FileManager.default.contentsOfDirectory(
                at: parent, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
              )
        else { return }
        for dir in subdirs {
            let stateURL = dir.appendingPathComponent(Self.stateFileName)
            guard let data = try? Data(contentsOf: stateURL),
                  let record = try? JSONDecoder().decode(DownloadRecord.self, from: data),
                  !record.segments.isEmpty
            else { continue }
            records[record.id] = record
            runtimes[record.id] = Runtime(state: .paused)
            order.append(record.id)
        }
    }

    private func destinationExists(named fileName: String) -> Bool {
        guard let dir = try? ModelLoader.modelsDirectory() else { return false }
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent(fileName).path)
    }

    // MARK: - Penyelesaian

    private func mergeParts(id: UUID) {
        guard let record = records[id], var runtime = runtimes[id] else { return }
        do {
            let dir = try ModelLoader.modelsDirectory()
            let destination = dir.appendingPathComponent(record.fileName)
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            FileManager.default.createFile(atPath: destination.path, contents: nil)
            let writer = try FileHandle(forWritingTo: destination)
            defer { try? writer.close() }
            for index in record.segments.indices {
                let reader = try FileHandle(forReadingFrom: partURL(for: record, index: index))
                defer { try? reader.close() }
                while true {
                    let chunk = try reader.read(upToCount: 1 << 20) ?? Data()
                    if chunk.isEmpty { break }
                    try writer.write(contentsOf: chunk)
                }
            }
            try ModelLoader.validateGGUFMagic(at: destination)
            let actualSize = try ModelLoader.fileSizeBytes(at: destination)
            let expected = record.expectedSize ?? (record.totalBytes > 0 ? record.totalBytes : nil)
            if let expected, expected > 0, actualSize != expected {
                try? FileManager.default.removeItem(at: destination)
                runtime.state = .failed
                runtime.errorMessage = "Ukuran file tidak cocok: diunduh \(actualSize) byte, diharapkan \(expected) byte. File dihapus."
                runtimes[id] = runtime
                publish()
                return
            }
            try ModelLoader.excludeFromBackup(destination)
            try? FileManager.default.removeItem(at: partsDirectory(for: record))
            runtime.state = .finished
            runtimes[id] = runtime
            publish()
            DispatchQueue.main.async { [weak self] in
                BackgroundSupport.notifyIfBackground(
                    title: "LlamaChat", body: "Download \(record.fileName) selesai."
                )
                self?.onFinished?()
            }
            startNextQueued()
        } catch {
            runtime.state = .failed
            runtime.errorMessage = "Gagal menggabungkan file: \(error.localizedDescription)"
            runtimes[id] = runtime
            publish()
            startNextQueued()
        }
    }

    // MARK: - Publikasi state ke UI

    private func publish() {
        let now = Date()
        var items: [DownloadItem] = []
        for id in order {
            guard let record = records[id], var runtime = runtimes[id],
                  let url = URL(string: record.urlString) else { continue }
            let received = record.segments.reduce(Int64(0)) { partial, segment in
                if segment.completed {
                    return partial + Self.segmentLength(segment, totalBytes: record.totalBytes)
                }
                return partial + segment.received
            }
            let elapsed = now.timeIntervalSince(runtime.lastSampleAt)
            if elapsed >= 0.25 {
                let instant = elapsed > 0 ? Double(received - runtime.lastSampleBytes) / elapsed : 0
                runtime.speedBytesPerSec = runtime.speedBytesPerSec == 0
                    ? instant
                    : runtime.speedBytesPerSec * 0.6 + instant * 0.4
                runtime.lastSampleAt = now
                runtime.lastSampleBytes = received
                runtimes[id] = runtime
            }
            let total = record.totalBytes
            let progress: Double
            if runtime.state == .finished {
                progress = 1
            } else if total > 0 {
                progress = min(1, Double(received) / Double(total))
            } else {
                progress = 0
            }
            // Fraksi per segmen untuk strip progres: segmen selesai = 1,
            // sisanya = byte tersimpan / panjang segmen.
            let fractions = record.segments.map { segment -> Double in
                if segment.completed { return 1 }
                let length = Self.segmentLength(segment, totalBytes: total)
                guard length > 0 else { return 0 }
                return min(1, Double(segment.received) / Double(length))
            }
            items.append(DownloadItem(
                id: id, url: url, fileName: record.fileName,
                state: runtime.state, progress: progress,
                receivedBytes: received, totalBytes: total,
                speedBytesPerSec: runtime.speedBytesPerSec,
                segmentsDone: record.segments.filter { $0.completed }.count,
                segmentCount: record.segments.count,
                activeSegments: runtime.workers.count,
                segmentFractions: fractions,
                errorMessage: runtime.errorMessage
            ))
        }
        // Diagnosis per segmen: kecepatan tiap segmen dari jendela
        // sampel >= 1 detik (byte tersimpan di workQueue, bukan dari
        // worker — supaya tidak ada baca lintas antrean).
        var diagnostics: [UUID: [SegmentDiagnostic]] = [:]
        for id in order {
            guard let record = records[id], var runtime = runtimes[id] else { continue }
            guard runtime.state == .downloading || runtime.state == .verifying || runtime.state == .paused else { continue }
            var rows: [SegmentDiagnostic] = []
            for (index, segment) in record.segments.enumerated() {
                let length = Self.segmentLength(segment, totalBytes: record.totalBytes)
                let received = segment.completed ? length : segment.received
                var speed = runtime.diagSpeeds[index] ?? 0
                if runtime.state == .downloading {
                    if let sample = runtime.diagSamples[index] {
                        let elapsed = now.timeIntervalSince(sample.at)
                        if elapsed >= 1.0 {
                            speed = elapsed > 0 ? Double(received - sample.bytes) / elapsed : 0
                            runtime.diagSpeeds[index] = speed
                            runtime.diagSamples[index] = (received, now)
                        }
                    } else {
                        runtime.diagSamples[index] = (received, now)
                    }
                } else {
                    speed = 0
                }
                let report = runtime.reports[index]
                rows.append(SegmentDiagnostic(
                    id: index,
                    isRunning: runtime.workers[index] != nil,
                    isCompleted: segment.completed,
                    receivedBytes: received,
                    expectedBytes: length,
                    speedBytesPerSec: max(0, speed),
                    statusCode: report?.statusCode,
                    networkProtocol: report?.networkProtocol,
                    timeToFirstByteMs: report?.timeToFirstByteMs,
                    retryCount: runtime.retryCounts[index, default: 0],
                    errorCount: runtime.errorCounts[index, default: 0]
                ))
            }
            runtimes[id] = runtime
            diagnostics[id] = rows
        }
        lastPublishAt = now
        let snapshot = items
        let diagnosticsSnapshot = diagnostics
        syncLiveActivity(with: snapshot)
        // Assertion background selagi ada download aktif: memberi
        // waktu ekstra saat app baru pindah ke background, sebelum
        // jeda-otomatis bekerja. Hanya panggil saat nilainya berubah.
        let downloadsActive = items.contains {
            $0.state == .downloading || $0.state == .probing || $0.state == .verifying
        }
        if downloadsActive != lastDownloadsActiveFlag {
            lastDownloadsActiveFlag = downloadsActive
            Task { @MainActor in
                BackgroundSupport.setDownloadsActive(downloadsActive)
            }
        }
        if Thread.isMainThread {
            downloads = snapshot
            segmentDiagnostics = diagnosticsSnapshot
        } else {
            DispatchQueue.main.async {
                self.downloads = snapshot
                self.segmentDiagnostics = diagnosticsSnapshot
            }
        }
    }

    private func publishThrottled() {
        if Date().timeIntervalSince(lastPublishAt) >= 0.25 {
            publish()
        }
    }

    // MARK: - Live Activity (Dynamic Island)

    /// Selaraskan Live Activity dengan download yang ditampilkan:
    /// download pertama yang sedang berjalan, memeriksa, atau
    /// terjeda. Selesai/gagal/batal = tidak ada yang ditampilkan,
    /// activity diakhiri. Update dibatasi (ganti state, atau progres
    /// bergerak >= 1%, atau >= 2 detik sejak update terakhir) karena
    /// sistem membatasi frekuensi update Live Activity.
    ///
    /// Kegagalan Live Activity (mis. dimatikan pengguna, atau
    /// extension tidak termuat di install unsigned) TIDAK mengganggu
    /// download: semua kegagalan ditelan diam-diam.
    private func syncLiveActivity(with items: [DownloadItem]) {
        let featured = items.first {
            $0.state == .downloading || $0.state == .verifying || $0.state == .paused
        }
        guard let featured else {
            endLiveActivity()
            return
        }
        if !liveActivityAdopted {
            liveActivityAdopted = true
            if let existing = Activity<DownloadActivityAttributes>.activities.first(
                where: { $0.attributes.downloadID == featured.id }
            ) {
                liveActivity = existing
                setLiveActivityStatus("Aktif (dipulihkan)")
            }
        }
        // Jangan membangkitkan Live Activity untuk download yang
        // sudah terjeda sejak sebelum app dibuka (mis. setelah
        // relaunch): activity hanya dimulai saat download berjalan.
        // Kalau activity lama masih hidup, tampilkan status terjedanya.
        if featured.state == .paused, liveActivity == nil {
            return
        }
        let state = DownloadActivityAttributes.ContentState(
            fileName: featured.fileName,
            receivedBytes: featured.receivedBytes,
            totalBytes: featured.totalBytes,
            progress: featured.progress,
            stateText: featured.state == .paused
                ? "Terjeda"
                : featured.state == .verifying ? "Memeriksa" : "Mengunduh",
            speedBytesPerSec: featured.state == .downloading ? featured.speedBytesPerSec : 0
        )
        if let activity = liveActivity {
            if activity.attributes.downloadID != featured.id {
                // Activity lama milik download lain: akhiri, lalu
                // mulai yang baru (kecuali yang tampil sedang jeda).
                endLiveActivity()
                if featured.state != .paused {
                    startLiveActivity(for: featured, state: state)
                }
                return
            }
            let now = Date()
            let progressDelta = abs(featured.progress - lastLiveActivityProgress)
            let stateChanged = lastLiveActivityState != featured.state
            guard stateChanged || progressDelta >= 0.01
                    || now.timeIntervalSince(lastLiveActivityUpdate) >= 2
            else { return }
            lastLiveActivityUpdate = now
            lastLiveActivityProgress = featured.progress
            lastLiveActivityState = featured.state
            Task { await activity.update(ActivityContent(state: state, staleDate: nil)) }
        } else {
            startLiveActivity(for: featured, state: state)
        }
    }

    private func startLiveActivity(
        for item: DownloadItem,
        state: DownloadActivityAttributes.ContentState
    ) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            setLiveActivityStatus("Nonaktif: Live Activity dimatikan di Pengaturan")
            return
        }
        do {
            let activity = try Activity.request(
                attributes: DownloadActivityAttributes(downloadID: item.id),
                content: ActivityContent(state: state, staleDate: nil),
                pushType: nil
            )
            liveActivity = activity
            lastLiveActivityUpdate = Date()
            lastLiveActivityProgress = item.progress
            lastLiveActivityState = item.state
            setLiveActivityStatus("Aktif")
        } catch {
            // Live Activity tidak tersedia: download tetap jalan normal.
            setLiveActivityStatus("Gagal: \(error.localizedDescription)")
        }
    }

    private func endLiveActivity() {
        guard let activity = liveActivity else { return }
        liveActivity = nil
        lastLiveActivityProgress = -1
        lastLiveActivityState = nil
        setLiveActivityStatus("Nonaktif")
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
    }

    private func setLiveActivityStatus(_ text: String) {
        if Thread.isMainThread {
            liveActivityStatus = text
        } else {
            DispatchQueue.main.async { self.liveActivityStatus = text }
        }
    }
}

// MARK: - Worker segmen (sesi sendiri ala MDM)

/// Satu segmen download: satu download task di sesi background
/// bersama (daemon sistem meneruskan transfer walau app pindah ke
/// background atau dibunuh), satu handle file part. Daemon menulis
/// ke file temp; worker menyalinnya (streaming) ke file part saat
/// task selesai. Manager hanya menerima hitungan byte
/// (`onProgress`, hop asinkron) dan laporan akhir (`onFinished`,
/// tepat satu kali).
///
/// `startingReceived` adalah byte yang sudah tersimpan saat worker
/// dibuat; `Range` diminta dari byte itu. File part direkonsiliasi
/// saat `start()`: ekor byte yang tidak tercatat dipotong supaya
/// isi file dan hitungan selalu cocok.
/// Laporan satu upaya segmen (untuk diagnosis kecepatan): diisi worker
/// saat selesai, dibaca manager di `segmentFinished`. Lingkup file
/// supaya bisa dipakai `SegmentWorker` (di luar kelas manager) dan
/// `Runtime` (di dalam kelas manager).
private struct SegmentAttemptReport {
    var statusCode: Int?
    var networkProtocol: String?
    var timeToFirstByteMs: Int?
}

/// Sesi background bersama + router delegate-nya untuk download
/// model. Satu sesi untuk semua segmen semua download: daemon
/// sistem (nsurlsessiond) meneruskan transfer walau app pindah ke
/// background atau dibunuh iOS, dan Live Activity tinggal
/// menampilkan progresnya.
///
/// Pola kecepatan yang dipertahankan dari sesi foreground lama
/// (yang membuat download secepat MDM): antrean delegate konkuren
/// + UA browser + segmen Range. Kunci: `isDiscretionary = false`
/// (tugas langsung jalan, tidak ditunda sistem) dan
/// `httpMaximumConnectionsPerHost` setinggi batas koneksi (satu sesi
/// bersama harus tetap boleh membuka banyak koneksi ke satu host,
/// seperti dulu satu sesi per segmen).
///
/// Router meneruskan callback ke `SegmentWorker` pemilik task
/// (dicari lewat `taskIdentifier`); callback untuk task tanpa
/// pemilik di proses ini (tugas yatim dari peluncuran sebelumnya)
/// dibatalkan — byte yang sudah tertulis di file part tetap utuh
/// dan dipakai lagi saat Lanjutkan, yang menghitung ulang dari
/// ukuran file di disk.
///
/// WAJIB download task: sesi background HANYA mendukung
/// download/upload task. Data task diputus daemon (-997) begitu
/// app di-background — terbukti di log perangkat MDM 1 Des 2026,
/// yang memakai pola sesi bersama yang sama.
final class BackgroundDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    static let shared = BackgroundDownloadDelegate()

    private var workers: [Int: SegmentWorker] = [:]
    private let lock = NSLock()

    // fileprivate: parameternya memakai SegmentWorker yang private
    // di file ini — method internal menggagalkan compile (run #164).
    fileprivate func register(taskIdentifier: Int, worker: SegmentWorker) {
        lock.lock()
        defer { lock.unlock() }
        workers[taskIdentifier] = worker
    }

    func unregister(taskIdentifier: Int) {
        lock.lock()
        defer { lock.unlock() }
        workers[taskIdentifier] = nil
    }

    /// Apakah task ini punya pemilik di proses ini. Dipakai
    /// rekonsiliasi sesi: tugas tanpa worker adalah yatim dari
    /// peluncuran sebelumnya.
    func hasWorker(taskIdentifier: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return workers[taskIdentifier] != nil
    }

    private func worker(for taskIdentifier: Int) -> SegmentWorker? {
        lock.lock()
        defer { lock.unlock() }
        return workers[taskIdentifier]
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let worker = worker(for: downloadTask.taskIdentifier) else {
            downloadTask.cancel()
            return
        }
        worker.urlSession(session, downloadTask: downloadTask, didWriteData: bytesWritten, totalBytesWritten: totalBytesWritten, totalBytesExpectedToWrite: totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let worker = worker(for: downloadTask.taskIdentifier) else { return }
        worker.urlSession(session, downloadTask: downloadTask, didFinishDownloadingTo: location)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let worker = worker(for: task.taskIdentifier) else { return }
        worker.urlSession(session, task: task, didCompleteWithError: error)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let worker = worker(for: task.taskIdentifier) else { return }
        worker.urlSession(session, task: task, didFinishCollecting: metrics)
    }

    /// Semua event sesi background selesai diproses: serahkan
    /// kembali kontrol ke sistem lewat completion handler yang
    /// dititipkan AppDelegate.
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        if let handler = BackgroundDownloadSession.takeBackgroundCompletionHandler() {
            handler()
        }
    }
}

/// Pemegang sesi background bersama. Sesi dibuat sekali per proses;
/// tidak ada pengaturan proxy/Wi-Fi di app ini, jadi tidak ada
/// sidik pengaturan yang membuatnya dibuat ulang.
enum BackgroundDownloadSession {
    static let identifier = "com.bangmujer.llamachat.downloads"

    private static let lock = NSLock()
    private static var session: URLSession?
    private static var backgroundCompletionHandler: (() -> Void)?

    /// Antrean delegate bersama: konkuren, supaya callback segmen
    /// yang berbeda boleh jalan bersamaan (ini yang membuat pola
    /// MDM cepat); callback untuk satu task tetap diserikan
    /// URLSession. Batas 64 menampung koneksi 1-60 tanpa antrean
    /// yang tersumbat.
    static let delegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 64
        queue.qualityOfService = .utility
        return queue
    }()

    static func sharedSession() -> URLSession {
        lock.lock()
        defer { lock.unlock() }
        if let existing = session { return existing }
        let config = URLSessionConfiguration.background(withIdentifier: identifier)
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 0
        config.waitsForConnectivity = true
        // Tugas yang dipicu pengguna harus langsung jalan, bukan
        // ditunda sistem sampai kondisi "ideal" (discretionary).
        config.isDiscretionary = false
        // Bangunkan app saat event sesi tiba (progres, selesai).
        config.sessionSendsLaunchEvents = true
        config.httpMaximumConnectionsPerHost = ModelDownloadManager.maxConnections
        let created = URLSession(
            configuration: config,
            delegate: BackgroundDownloadDelegate.shared,
            delegateQueue: delegateQueue
        )
        session = created
        return created
    }

    /// Sesi yang sudah direkonsiliasi: hanya sesi yang baru dibuat
    /// yang direkonsiliasi, sekali.
    private static var reconciledSession: URLSession?

    /// Buat sesi SEGERA saat app diluncurkan (termasuk saat sistem
    /// membangunkan app di background untuk event sesi), supaya
    /// daemon menyambungkan kembali tugas-tugas lama ke delegate
    /// proses ini SEBELUM ada tugas baru dibuat. Pola malas yang
    /// lama membuat tugas baru setelah kill gagal -997 massal di
    /// MDM (log perangkat 1 Des 2026) — pola yang sama di sini.
    /// Memanggilnya berulang aman: sesi yang sudah ada dipakai
    /// lagi, dan rekonsiliasi hanya jalan sekali per sesi baru.
    static func ensureSession() {
        let created = sharedSession()
        lock.lock()
        let needsReconcile = reconciledSession !== created
        if needsReconcile { reconciledSession = created }
        lock.unlock()
        guard needsReconcile else { return }
        created.getAllTasks { tasks in
            var cancelled = 0
            for task in tasks where !BackgroundDownloadDelegate.shared.hasWorker(taskIdentifier: task.taskIdentifier) {
                task.cancel()
                cancelled += 1
            }
            if cancelled > 0 {
                print("[DL] tugas yatim dari peluncuran sebelumnya dibatalkan: \(cancelled) (byte di disk utuh, dipakai resume)")
            }
        }
    }

    static func storeBackgroundCompletionHandler(_ handler: @escaping () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        backgroundCompletionHandler = handler
    }

    static func takeBackgroundCompletionHandler() -> (() -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        let handler = backgroundCompletionHandler
        backgroundCompletionHandler = nil
        return handler
    }
}

private final class SegmentWorker: NSObject, URLSessionDownloadDelegate {

    enum Outcome {
        /// Selesai bersih; `received` = total byte di file part.
        case completed(received: Int64)
        /// Gagal (error jaringan / tulis / status HTTP).
        case failed(Error)
        /// Server mengabaikan Range (HTTP 200 untuk request Range):
        /// manager harus mengulang sebagai satu file utuh.
        case rangeIgnored
        /// Dibatalkan (Jeda/Batal/gagal lain): tidak ada aksi.
        case cancelled
    }

    private let url: URL
    private let partURL: URL
    private let range: (start: Int64, end: Int64)?
    private let startingReceived: Int64
    /// Kunci tugas untuk log/adopsi: ID download + indeks segmen.
    private let downloadID: UUID
    private let segmentIndex: Int

    var onProgress: ((Int64) -> Void)?
    var onFinished: ((Outcome) -> Void)?

    private var task: URLSessionDownloadTask?
    private var handle: FileHandle?
    private var received: Int64 = 0
    /// Total byte yang dilaporkan `didWriteData` sejauh ini;
    /// dipakai menghitung delta progres per callback.
    private var lastTotalWritten: Int64 = 0
    private var responseError: Error?
    private var sawRangeIgnored = false
    private var finished = false
    /// Kunci penutup worker: `finish` bisa dipanggil dari jalur
    /// metrik dan dari timer fallback yang berjalan di antrean
    /// delegate bersama — hanya satu yang boleh menutup.
    private let finishLock = NSLock()
    /// Diagnosis upaya ini: status HTTP, kapan mulai, kapan byte
    /// pertama tiba, dan metrik transaksi terakhir (protokol yang
    /// ternegosiasi + TTFB, dari `didFinishCollecting`). Dibaca
    /// manager saat worker selesai.
    private var statusCode: Int?
    private var startedAt: Date?
    private var firstDataAt: Date?
    private var pendingMetrics: URLSessionTaskTransactionMetrics?
    /// Outcome yang menunggu metrik tiba; metrik sudah tiba atau
    /// timer fallback habis baru worker ditutup.
    private var storedOutcome: Outcome?
    private var sawMetrics = false
    /// Antrean delegate sesi ini: timer fallback dijalankan lewat
    /// antrean yang sama supaya penutupan worker tidak balapan
    /// dengan callback delegate.
    private var callbackQueue: OperationQueue?
    var lastAttemptReport: SegmentAttemptReport?

    init(url: URL, partURL: URL, startingReceived: Int64, range: (start: Int64, end: Int64)?, downloadID: UUID, segmentIndex: Int) {
        self.url = url
        self.partURL = partURL
        self.startingReceived = startingReceived
        self.range = range
        self.received = startingReceived
        self.downloadID = downloadID
        self.segmentIndex = segmentIndex
        super.init()
    }

    /// Rekonsiliasi file part, buka handle, buat task di sesi
    /// background bersama, mulai. Dipanggil di `workQueue` manager.
    /// Mengembalikan false kalau file part tidak bisa disiapkan
    /// (manager memakai jalur retry).
    @discardableResult
    func start() -> Bool {
        do {
            try preparePartFile()
        } catch {
            finish(with: .failed(error))
            return false
        }
        // Sesi background bersama (daemon sistem meneruskan download
        // walau app di-background/dibunuh). Worker tidak lagi punya
        // sesi sendiri: delegate-nya router bersama.
        self.callbackQueue = BackgroundDownloadSession.delegateQueue
        let session = BackgroundDownloadSession.sharedSession()
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(ModelDownloadManager.userAgentForWorker, forHTTPHeaderField: "User-Agent")
        if let range {
            let from = range.start + received
            request.setValue("bytes=\(from)-\(range.end)", forHTTPHeaderField: "Range")
        }
        let task = session.downloadTask(with: request)
        task.taskDescription = "llama:\(downloadID.uuidString):\(segmentIndex)"
        self.task = task
        startedAt = Date()
        BackgroundDownloadDelegate.shared.register(taskIdentifier: task.taskIdentifier, worker: self)
        task.resume()
        return true
    }

    func cancel() {
        // Hanya task-nya yang dibatalkan — sesi dipakai bersama dan
        // tidak boleh di-invalidate.
        task?.cancel()
    }

    /// Siapkan file part: buat direktori/file bila perlu, potong ekor
    /// yang tidak tercatat, posisikan handle di byte terakhir yang
    /// tersimpan. `received` disesuaikan ke isi file yang nyata.
    private func preparePartFile() throws {
        let dir = partURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: partURL.path) {
            FileManager.default.createFile(atPath: partURL.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: partURL)
        let attributes = try FileManager.default.attributesOfItem(atPath: partURL.path)
        let actualSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let kept = min(startingReceived, actualSize)
        if actualSize > kept {
            try handle.truncate(atOffset: UInt64(kept))
        }
        try handle.seek(toOffset: UInt64(kept))
        received = kept
        self.handle = handle
    }

    private func finish(with outcome: Outcome) {
        finishLock.lock()
        guard !finished else {
            finishLock.unlock()
            return
        }
        finished = true
        finishLock.unlock()
        // Bekukan laporan diagnosis upaya ini sebelum task dilepas:
        // protokol + TTFB dari metrik transaksi, fallback ke selisih
        // byte-pertama vs mulai bila metrik tak ada.
        var timeToFirstByteMs: Int?
        if let metrics = pendingMetrics,
           let fetchStart = metrics.fetchStartDate,
           let responseStart = metrics.responseStartDate {
            timeToFirstByteMs = Int(responseStart.timeIntervalSince(fetchStart) * 1000)
        } else if let startedAt, let firstDataAt {
            timeToFirstByteMs = Int(firstDataAt.timeIntervalSince(startedAt) * 1000)
        }
        lastAttemptReport = SegmentAttemptReport(
            statusCode: statusCode,
            networkProtocol: pendingMetrics?.networkProtocolName,
            timeToFirstByteMs: timeToFirstByteMs
        )
        if let handle {
            try? handle.close()
            self.handle = nil
        }
        // Sesi dipakai bersama: jangan di-invalidate. Batalkan
        // pendaftaran routing supaya callback telat untuk task ini
        // diabaikan router.
        if let task {
            BackgroundDownloadDelegate.shared.unregister(taskIdentifier: task.taskIdentifier)
        }
        task = nil
        onFinished?(outcome)
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if firstDataAt == nil { firstDataAt = Date() }
        let delta = totalBytesWritten - lastTotalWritten
        lastTotalWritten = totalBytesWritten
        guard delta > 0 else { return }
        onProgress?(delta)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // Validasi respons di sini (dulu di didReceive response):
        // download task tidak punya callback respons terpisah.
        guard let http = downloadTask.response as? HTTPURLResponse else {
            let error = NSError(
                domain: "LlamaChatDownload", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Server tidak merespons dengan benar."]
            )
            responseError = error
            complete(with: .failed(error))
            return
        }
        statusCode = http.statusCode
        if range != nil {
            if http.statusCode == 200 {
                // Server mengabaikan Range: jangan salin (file temp
                // berisi file utuh); manager mengulang sebagai satu
                // file utuh.
                sawRangeIgnored = true
                complete(with: .rangeIgnored)
                return
            }
            guard http.statusCode == 206 else {
                let error = NSError(
                    domain: "LlamaChatDownload", code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "Server menolak download (HTTP \(http.statusCode))."]
                )
                responseError = error
                complete(with: .failed(error))
                return
            }
        } else {
            guard http.statusCode == 200 || http.statusCode == 206 else {
                let error = NSError(
                    domain: "LlamaChatDownload", code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "Server menolak download (HTTP \(http.statusCode))."]
                )
                responseError = error
                complete(with: .failed(error))
                return
            }
        }
        guard let handle else {
            let error = NSError(
                domain: "LlamaChatDownload", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "File part tidak siap."]
            )
            complete(with: .failed(error))
            return
        }
        // Salin file temp ke file part (append), streaming 1 MB per
        // baca supaya RAM tidak menampung satu segmen utuh. Byte
        // yang menempel dihitung dari hasil salinan; kalau task
        // gagal, salinan tidak pernah jalan dan Lanjutkan menghitung
        // ulang dari ukuran file di disk.
        do {
            let source = try FileHandle(forReadingFrom: location)
            defer { try? source.close() }
            while let chunk = try source.read(upToCount: 1 << 20), !chunk.isEmpty {
                try handle.write(contentsOf: chunk)
                received += Int64(chunk.count)
            }
        } catch {
            complete(with: .failed(error))
            return
        }
        complete(with: .completed(received: received))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // didFinishDownloadingTo sudah menyelesaikan upaya ini
        // (selesai/gagal/Range diabaikan); didComplete yang datang
        // sesudahnya tidak boleh menimpa outcome-nya. Jalur ini
        // hanya untuk kegagalan tanpa didFinish (jaringan putus,
        // dibatalkan).
        guard storedOutcome == nil else { return }
        let outcome: Outcome
        if sawRangeIgnored {
            outcome = .rangeIgnored
        } else if let error {
            let nsError = error as NSError
            if nsError.code == NSURLErrorCancelled, responseError == nil {
                outcome = .cancelled
            } else if let responseError {
                outcome = .failed(responseError)
            } else {
                outcome = .failed(error)
            }
        } else if let responseError {
            outcome = .failed(responseError)
        } else {
            outcome = .completed(received: received)
        }
        complete(with: outcome)
    }

    /// Metrik transaksi (protokol ternegosiasi + TTFB) tiba lewat
    /// delegate ini, setelah `didCompleteWithError`. Simpan metrik
    /// terakhir lalu tutup worker bila outcome sudah ada.
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        pendingMetrics = metrics.transactionMetrics.last
        sawMetrics = true
        maybeFinish()
    }

    /// Simpan outcome, tutup begitu metrik tiba. Timer fallback 2
    /// detik menutup worker bila metrik tidak kunjung tiba (hasil
    /// tetap dilaporkan, tanpa protokol/TTFB dari metrik).
    private func complete(with outcome: Outcome) {
        storedOutcome = outcome
        maybeFinish()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, let queue = self.callbackQueue else { return }
            queue.addOperation { [weak self] in self?.finishAfterMetricsTimeout() }
        }
    }

    private func maybeFinish() {
        guard !finished, sawMetrics, let outcome = storedOutcome else { return }
        finish(with: outcome)
    }

    private func finishAfterMetricsTimeout() {
        guard !finished, let outcome = storedOutcome else { return }
        finish(with: outcome)
    }
}

extension ModelDownloadManager {
    /// User-Agent untuk worker segmen (dipakai dari SegmentWorker).
    static var userAgentForWorker: String { userAgent }
}

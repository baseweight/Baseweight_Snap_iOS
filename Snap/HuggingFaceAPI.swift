import Foundation

struct DynamicCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int?
    
    init(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }
    
    init?(intValue: Int) {
        self.intValue = intValue
        self.stringValue = String(intValue)
    }
}

struct HuggingFaceRepository {
    let id: String
    let modelId: String
    let author: String
    let sha: String
    let isVLM: Bool
    let architecture: VLMArchitecture
    let files: [HuggingFaceFile]
}

struct HuggingFaceFile: Codable {
    let rfilename: String
    let size: Int64?
    let lfs: HuggingFaceLFS?
    
    enum CodingKeys: String, CodingKey {
        case rfilename = "path"
        case size
        case lfs
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        rfilename = try container.decode(String.self, forKey: .rfilename)
        
        // Handle size field flexibly - it might be missing or different type
        if let sizeInt = try? container.decode(Int64.self, forKey: .size) {
            size = sizeInt
        } else if let sizeString = try? container.decode(String.self, forKey: .size) {
            size = Int64(sizeString) ?? 0
        } else {
            size = 0
        }
        
        lfs = try? container.decode(HuggingFaceLFS.self, forKey: .lfs)
    }
}

struct HuggingFaceLFS: Codable {
    let oid: String
    let size: Int64
    let pointerSize: Int64?
    
    enum CodingKeys: String, CodingKey {
        case oid
        case size
        case pointerSize = "pointer_size"
    }
}

enum VLMArchitecture: Codable {
    case unified
    case separated
    case unknown
}

struct ManifestResponse: Codable {
    let ggufFile: ManifestFile?
    let mmprojFile: ManifestFile?
}

struct ManifestFile: Codable {
    let rfilename: String
    let size: Int64?
}

enum HuggingFaceError: Error, LocalizedError {
    case invalidURL
    case networkError(String)
    case invalidRepository
    case notVLM
    case noGGUFFiles
    case decodingError(String)
    
    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid repository URL"
        case .networkError(let message):
            return "Network error: \(message)"
        case .invalidRepository:
            return "Repository not found or invalid"
        case .notVLM:
            return "Repository is not a Vision Language Model"
        case .noGGUFFiles:
            return "No GGUF files found in repository"
        case .decodingError(let message):
            return "Failed to decode response: \(message)"
        }
    }
}

class HuggingFaceAPI {
    static let shared = HuggingFaceAPI()
    
    private let baseURL = "https://huggingface.co/api"
    private let session = URLSession.shared
    
    private init() {}
    
    func validateRepository(_ repositoryURL: String) async throws -> HuggingFaceRepository {
        let modelId = try extractModelId(from: repositoryURL)
        
        // Try the manifest API first for auto-detection
        do {
            let manifest = try await fetchManifest(modelId: modelId)
            return try createRepositoryFromManifest(manifest, modelId: modelId)
        } catch {
            print("Manifest API failed, falling back to file tree API: \(error)")
            // Fallback to original method
            return try await validateRepositoryLegacy(modelId: modelId)
        }
    }
    
    private func validateRepositoryLegacy(modelId: String) async throws -> HuggingFaceRepository {
        async let repoInfo = fetchRepositoryInfo(modelId: modelId)
        async let files = fetchRepositoryFiles(modelId: modelId)
        
        let (info, fileList) = try await (repoInfo, files)
        
        let ggufFiles = filterGGUFFiles(fileList)
        guard !ggufFiles.isEmpty else {
            throw HuggingFaceError.noGGUFFiles
        }
        
        let architecture = detectVLMArchitecture(files: ggufFiles)
        let isVLM = try await checkIsVLM(modelId: modelId, files: ggufFiles)
        
        guard isVLM else {
            throw HuggingFaceError.notVLM
        }
        
        return HuggingFaceRepository(
            id: info.id,
            modelId: modelId,
            author: info.author ?? "",
            sha: info.sha,
            isVLM: isVLM,
            architecture: architecture,
            files: ggufFiles
        )
    }
    
    private func extractModelId(from url: String) throws -> String {
        let cleanURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        
        if let urlComponents = URLComponents(string: cleanURL),
           let host = urlComponents.host,
           host.contains("huggingface.co") {
            let pathComponents = urlComponents.path.components(separatedBy: "/").filter { !$0.isEmpty }
            guard pathComponents.count >= 2 else {
                throw HuggingFaceError.invalidURL
            }
            return "\(pathComponents[0])/\(pathComponents[1])"
        }
        
        if cleanURL.contains("/") && !cleanURL.hasPrefix("http") {
            return cleanURL
        }
        
        throw HuggingFaceError.invalidURL
    }
    
    private func fetchRepositoryInfo(modelId: String) async throws -> RepositoryInfo {
        let url = URL(string: "\(baseURL)/models/\(modelId)")!
        
        do {
            let (data, response) = try await session.data(from: url)
            
            guard let httpResponse = response as? HTTPURLResponse else {
                throw HuggingFaceError.networkError("Invalid response")
            }
            
            guard httpResponse.statusCode == 200 else {
                if httpResponse.statusCode == 404 {
                    throw HuggingFaceError.invalidRepository
                }
                if let responseString = String(data: data, encoding: .utf8) {
                    print("HTTP \(httpResponse.statusCode) Response: \(responseString)")
                }
                throw HuggingFaceError.networkError("HTTP \(httpResponse.statusCode)")
            }
            
            // Log the raw response for debugging
            if let responseString = String(data: data, encoding: .utf8) {
                print("Repository Info API Response: \(responseString)")
            }
            
            let info = try JSONDecoder().decode(RepositoryInfo.self, from: data)
            return info
        } catch let decodingError as DecodingError {
            print("Repository info decoding error: \(decodingError)")
            throw HuggingFaceError.decodingError(decodingError.localizedDescription)
        } catch let error as HuggingFaceError {
            throw error
        } catch {
            throw HuggingFaceError.networkError(error.localizedDescription)
        }
    }
    
    private func fetchRepositoryFiles(modelId: String) async throws -> [HuggingFaceFile] {
        let url = URL(string: "\(baseURL)/models/\(modelId)/tree/main")!
        
        do {
            let (data, response) = try await session.data(from: url)
            
            guard let httpResponse = response as? HTTPURLResponse else {
                throw HuggingFaceError.networkError("Invalid response")
            }
            
            guard httpResponse.statusCode == 200 else {
                if let responseString = String(data: data, encoding: .utf8) {
                    print("HTTP \(httpResponse.statusCode) Response: \(responseString)")
                }
                throw HuggingFaceError.networkError("HTTP \(httpResponse.statusCode)")
            }
            
            // Log the raw response for debugging
            if let responseString = String(data: data, encoding: .utf8) {
                print("Files API Response: \(responseString)")
            }
            
            let files = try JSONDecoder().decode([HuggingFaceFile].self, from: data)
            return files
        } catch let decodingError as DecodingError {
            print("Decoding error details: \(decodingError)")
            throw HuggingFaceError.decodingError(decodingError.localizedDescription)
        } catch let error as HuggingFaceError {
            throw error
        } catch {
            throw HuggingFaceError.decodingError(error.localizedDescription)
        }
    }
    
    private func filterGGUFFiles(_ files: [HuggingFaceFile]) -> [HuggingFaceFile] {
        let ggufFiles = files.filter { $0.rfilename.lowercased().hasSuffix(".gguf") }
        return selectBestQuantizedFiles(ggufFiles)
    }

    // Extract quantization type from filename (e.g., "Q8_0", "f16", "Q4_K_M")
    private func extractQuantization(from filename: String) -> String? {
        // Remove .gguf extension
        let nameWithoutExt = filename.replacingOccurrences(of: ".gguf", with: "", options: .caseInsensitive)

        // Common quantization patterns at the end of filename
        // Examples: Q8_0, Q4_K_M, f16, f32, Q5_K_S, etc.
        let quantPatterns = [
            "Q8_0", "Q6_K", "Q5_K_M", "Q5_K_S", "Q5_1", "Q5_0",
            "Q4_K_M", "Q4_K_S", "Q4_1", "Q4_0",
            "Q3_K_M", "Q3_K_S", "Q3_K_L",
            "Q2_K", "Q2_K_S",
            "f16", "f32"
        ]

        // Check if filename ends with any of these patterns
        for pattern in quantPatterns {
            if nameWithoutExt.hasSuffix("-" + pattern) || nameWithoutExt.hasSuffix("_" + pattern) {
                return pattern
            }
        }

        return nil
    }

    // Rank quantization quality (higher is better)
    // Preference: Q8_0 > f16 > lower quantizations
    private func quantizationRank(_ quant: String?) -> Int {
        guard let quant = quant else { return -1 }

        // Higher numbers = better quality
        // Q8_0 is preferred over f16 (as requested)
        switch quant {
        case "Q8_0": return 100  // Most preferred
        case "f16": return 90    // Second preference
        case "f32": return 85    // f32 is larger than f16, less efficient
        case "Q6_K": return 70
        case "Q5_K_M": return 65
        case "Q5_K_S": return 63
        case "Q5_1": return 62
        case "Q5_0": return 60
        case "Q4_K_M": return 55
        case "Q4_K_S": return 53
        case "Q4_1": return 52
        case "Q4_0": return 50
        case "Q3_K_L": return 43
        case "Q3_K_M": return 42
        case "Q3_K_S": return 40
        case "Q2_K": return 30
        case "Q2_K_S": return 28
        default: return 0
        }
    }

    // Select the best quantized file for each type (mmproj and main model)
    private func selectBestQuantizedFiles(_ files: [HuggingFaceFile]) -> [HuggingFaceFile] {
        // Separate mmproj files from main model files
        var mmprojFiles: [HuggingFaceFile] = []
        var mainModelFiles: [HuggingFaceFile] = []

        for file in files {
            if file.rfilename.lowercased().contains("mmproj") {
                mmprojFiles.append(file)
            } else {
                mainModelFiles.append(file)
            }
        }

        var selectedFiles: [HuggingFaceFile] = []

        // Select best mmproj file if any exist
        if !mmprojFiles.isEmpty {
            let bestMmproj = mmprojFiles.max { file1, file2 in
                let rank1 = quantizationRank(extractQuantization(from: file1.rfilename))
                let rank2 = quantizationRank(extractQuantization(from: file2.rfilename))
                return rank1 < rank2  // max will select the one with higher rank
            }
            if let best = bestMmproj {
                selectedFiles.append(best)
            }
        }

        // Select best main model file if any exist
        if !mainModelFiles.isEmpty {
            let bestMainModel = mainModelFiles.max { file1, file2 in
                let rank1 = quantizationRank(extractQuantization(from: file1.rfilename))
                let rank2 = quantizationRank(extractQuantization(from: file2.rfilename))
                return rank1 < rank2  // max will select the one with higher rank
            }
            if let best = bestMainModel {
                selectedFiles.append(best)
            }
        }

        print("Selected \(selectedFiles.count) best quantized files from \(files.count) total GGUF files:")
        for file in selectedFiles {
            let quant = extractQuantization(from: file.rfilename) ?? "unknown"
            print("  - \(file.rfilename) (quantization: \(quant))")
        }

        return selectedFiles
    }
    
    private func detectVLMArchitecture(files: [HuggingFaceFile]) -> VLMArchitecture {
        let hasMMProj = files.contains { $0.rfilename.lowercased().contains("mmproj") }
        let hasMultipleGGUF = files.count > 1
        
        if hasMMProj || hasMultipleGGUF {
            return .separated
        } else if files.count == 1 {
            return .unified
        } else {
            return .unknown
        }
    }
    
    private func checkIsVLM(modelId: String, files: [HuggingFaceFile]) async throws -> Bool {
        let hasMMProj = files.contains { $0.rfilename.lowercased().contains("mmproj") }
        let hasVisionKeywords = files.contains { file in
            let filename = file.rfilename.lowercased()
            return filename.contains("vision") || 
                   filename.contains("vlm") || 
                   filename.contains("multimodal") ||
                   filename.contains("clip")
        }
        
        if hasMMProj || hasVisionKeywords {
            return true
        }
        
        do {
            let repoInfo = try await fetchRepositoryInfo(modelId: modelId)
            return checkVLMFromTags(repoInfo.tags) || checkVLMFromPipeline(repoInfo.pipelineTag)
        } catch {
            return false
        }
    }
    
    private func checkVLMFromTags(_ tags: [String]?) -> Bool {
        guard let tags = tags else { return false }
        let vlmTags = ["multimodal", "vision", "image-text-to-text", "vlm", "vision-language"]
        return tags.contains { tag in
            vlmTags.contains { vlmTag in tag.lowercased().contains(vlmTag) }
        }
    }
    
    private func checkVLMFromPipeline(_ pipelineTag: String?) -> Bool {
        guard let pipeline = pipelineTag else { return false }
        return pipeline.lowercased().contains("image-text-to-text") || 
               pipeline.lowercased().contains("multimodal")
    }
    
    private func fetchManifest(modelId: String) async throws -> ManifestResponse {
        let url = URL(string: "\(baseURL)/v2/\(modelId)/manifests/latest")!
        
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("llama-cpp", forHTTPHeaderField: "User-Agent")
        
        do {
            let (data, response) = try await session.data(for: request)
            
            guard let httpResponse = response as? HTTPURLResponse else {
                throw HuggingFaceError.networkError("Invalid response")
            }
            
            guard httpResponse.statusCode == 200 else {
                if httpResponse.statusCode == 404 {
                    throw HuggingFaceError.invalidRepository
                }
                if let responseString = String(data: data, encoding: .utf8) {
                    print("Manifest HTTP \(httpResponse.statusCode) Response: \(responseString)")
                }
                throw HuggingFaceError.networkError("HTTP \(httpResponse.statusCode)")
            }
            
            if let responseString = String(data: data, encoding: .utf8) {
                print("Manifest API Response: \(responseString)")
            }
            
            let manifest = try JSONDecoder().decode(ManifestResponse.self, from: data)
            return manifest
        } catch let decodingError as DecodingError {
            print("Manifest decoding error: \(decodingError)")
            throw HuggingFaceError.decodingError(decodingError.localizedDescription)
        } catch let error as HuggingFaceError {
            throw error
        } catch {
            throw HuggingFaceError.networkError(error.localizedDescription)
        }
    }
    
    private func createRepositoryFromManifest(_ manifest: ManifestResponse, modelId: String) throws -> HuggingFaceRepository {
        var files: [HuggingFaceFile] = []
        
        // Add main GGUF file
        if let ggufFile = manifest.ggufFile {
            let file = createHuggingFaceFile(
                filename: ggufFile.rfilename,
                size: ggufFile.size ?? 0
            )
            files.append(file)
        }
        
        // Add mmproj file if present
        if let mmprojFile = manifest.mmprojFile {
            let file = createHuggingFaceFile(
                filename: mmprojFile.rfilename,
                size: mmprojFile.size ?? 0
            )
            files.append(file)
        }
        
        guard !files.isEmpty else {
            throw HuggingFaceError.noGGUFFiles
        }
        
        let architecture: VLMArchitecture = manifest.mmprojFile != nil ? .separated : .unified
        
        return HuggingFaceRepository(
            id: modelId,
            modelId: modelId,
            author: modelId.components(separatedBy: "/").first ?? "",
            sha: "main",
            isVLM: true, // If manifest API works, it's a VLM
            architecture: architecture,
            files: files
        )
    }
    
    private func createHuggingFaceFile(filename: String, size: Int64) -> HuggingFaceFile {
        // Create JSON data for the file
        let jsonData = """
        {
            "path": "\(filename)",
            "size": \(size)
        }
        """.data(using: .utf8)!
        
        // Decode using the existing HuggingFaceFile decoder
        let decoder = JSONDecoder()
        do {
            return try decoder.decode(HuggingFaceFile.self, from: jsonData)
        } catch {
            // Fallback - this shouldn't happen but provides safety
            fatalError("Failed to create HuggingFaceFile: \(error)")
        }
    }
}

struct RepositoryInfo: Codable {
    let id: String
    let author: String?
    let sha: String
    let tags: [String]?
    let pipelineTag: String?
    
    enum CodingKeys: String, CodingKey {
        case id = "modelId"
        case author
        case sha
        case tags
        case pipelineTag = "pipeline_tag"
    }
    
    init(from decoder: Decoder) throws {
        // Try decoding with standard keys first
        let container = try decoder.container(keyedBy: CodingKeys.self)
        
        // Try both "modelId" and "id" fields
        if let modelId = try? container.decode(String.self, forKey: .id) {
            id = modelId
        } else {
            // Try to decode from "id" field using dynamic container
            let dynamicContainer = try decoder.container(keyedBy: DynamicCodingKey.self)
            let dynamicKey = DynamicCodingKey(stringValue: "id")
            if let idValue = try? dynamicContainer.decode(String.self, forKey: dynamicKey) {
                id = idValue
            } else {
                throw DecodingError.keyNotFound(CodingKeys.id, DecodingError.Context(codingPath: container.codingPath, debugDescription: "No id or modelId found"))
            }
        }
        
        author = try? container.decode(String.self, forKey: .author)
        sha = try container.decode(String.self, forKey: .sha)
        tags = try? container.decode([String].self, forKey: .tags)
        pipelineTag = try? container.decode(String.self, forKey: .pipelineTag)
    }
}
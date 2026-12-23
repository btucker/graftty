#if os(macOS)
import Foundation
import CryptoKit

extension CloudConnection {
    public func checkAWSProfile(executor: any CLIExecutor = CLIRunner()) async throws {
        _ = try await verifiedAWSCredentials(executor: executor)
    }

    func verifiedAWSCredentials(executor: any CLIExecutor) async throws -> CloudAWSSigner.Credentials {
        try AWSProviderPreferences(profile: profile, regions: [region]).validate()
        do {
            let credentials: CloudAWSSigner.Credentials
            do {
                credentials = try await CloudAWSSigner.exportCredentials(profile: profile, executor: executor)
            } catch CLIError.nonZeroExit(_, let code, _) {
                // CLI v1 rejects export-credentials before it reads the profile.
                // Other parse errors also exit 2, so confirm the version first.
                if code == 2,
                   let version = try? await executor.run(command: "aws", args: ["--version"],
                                                         at: NSHomeDirectory(), timeout: .seconds(5)),
                   version.stdout.hasPrefix("aws-cli/1.") || version.stderr.hasPrefix("aws-cli/1.") {
                    throw ProviderError("Graftty found AWS CLI v1, which can’t export credentials. Install AWS CLI v2, then restart Graftty and check the profile again.")
                }
                credentials = try await signInToAWS(executor: executor, exportExitCode: code)
            }
            // Shared credentials files can retain expired session tokens. The CLI
            // exports those successfully without an Expiration field.
            if credentials.SessionToken != nil && credentials.Expiration == nil {
                try await verifyAWSSession(executor: executor)
            }
            return credentials
        } catch CLIError.notFound {
            throw ProviderError("Graftty couldn’t find AWS CLI v2 on this Mac.")
        } catch CLIError.timedOut {
            throw ProviderError("AWS profile check timed out. Finish signing in from Terminal, then try again.")
        } catch CLIError.launchFailed {
            throw ProviderError("Graftty couldn’t start the AWS CLI. Check the AWS CLI v2 installation on this Mac.")
        } catch is DecodingError {
            throw ProviderError("AWS CLI returned invalid credential JSON. Check that AWS CLI v2 supports configure export-credentials.")
        } catch let error as ProviderError {
            throw error
        } catch {
            throw ProviderError("AWS credentials unavailable. Check the profile name and sign in from Terminal using your profile’s login method.")
        }
    }

    private func verifyAWSSession(executor: any CLIExecutor) async throws {
        do {
            _ = try await executor.run(command: "aws", args: [
                "sts", "get-caller-identity", "--profile", profile, "--region", region,
                "--output", "json", "--no-cli-pager", "--no-cli-auto-prompt"
            ], at: NSHomeDirectory(), timeout: .seconds(30))
        } catch CLIError.timedOut {
            throw ProviderError("AWS STS verification timed out. Check network access and try again.")
        } catch CLIError.nonZeroExit(_, _, let stderr) {
            if stderr.contains("ExpiredToken") {
                throw ProviderError("AWS STS reports that this session has expired. Refresh the selected profile with your usual sign-in tool, then check again.")
            }
            throw ProviderError("AWS STS couldn’t verify the session. Check network access and run aws sts get-caller-identity with the selected profile and region in Terminal.")
        }
    }

    private func signInToAWS(executor: any CLIExecutor, exportExitCode: Int32) async throws -> CloudAWSSigner.Credentials {
        let options = ["--profile", profile, "--no-cli-pager", "--no-cli-auto-prompt"]
        func configured(_ key: String) async throws -> Bool {
            let result = try await executor.capture(command: "aws", args: ["configure", "get", key] + options,
                                                    at: NSHomeDirectory(), timeout: .seconds(10))
            return result.exitCode == 0 && !result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        // Match CLI precedence when an SSO profile retains an old login_session.
        // Never run aws login on an unknown profile because it can create one.
        let isSSO: Bool
        if try await configured("sso_session") {
            isSSO = true
        } else {
            isSSO = try await configured("sso_start_url")
        }
        var args: [String]
        if isSSO {
            args = ["sso", "login"] + options
        } else if try await configured("login_session") {
            args = ["login"] + options
            // Without a region the CLI prompts on stdin, which the sheet cannot answer.
            if try await !configured("region") { args += ["--region", region] }
        } else {
            throw ProviderError("aws configure export-credentials failed (exit \(exportExitCode)). If another tool manages this profile, refresh it and check that Graftty and Terminal use the same AWS credentials file.")
        }

        do {
            _ = try await executor.run(command: "aws", args: args, at: NSHomeDirectory(), timeout: .seconds(180))
        } catch CLIError.nonZeroExit {
            let name = isSSO ? "aws sso login" : "aws login"
            throw ProviderError("AWS sign-in failed. Run \(name) with --profile for the selected profile in Terminal, then try again.")
        }
        do {
            return try await CloudAWSSigner.exportCredentials(profile: profile, executor: executor)
        } catch CLIError.nonZeroExit {
            let name = isSSO ? "AWS SSO" : "AWS"
            throw ProviderError("After \(name) sign-in, the CLI couldn’t load credentials. Check the profile’s account and role access.")
        }
    }
}

/// IAM profile resolution stays with AWS CLI v2, including SSO and role profiles.
/// Credentials never enter the connection model, command arguments or diagnostics.
actor CloudAWSSigner {
    struct Credentials: Decodable, Sendable {
        let AccessKeyId: String
        let SecretAccessKey: String
        let SessionToken: String?
        let Expiration: String?
    }

    private var cached: (credentials: Credentials, until: Date)?
    private let profile: String
    private let executor: any CLIExecutor
    init(profile: String, executor: any CLIExecutor = CLIRunner()) {
        self.profile = profile
        self.executor = executor
    }

    fileprivate static func exportCredentials(profile: String, executor: any CLIExecutor) async throws -> Credentials {
        let output = try await executor.run(command: "aws", args: [
            "configure", "export-credentials", "--format", "process", "--profile", profile,
            "--no-cli-pager", "--no-cli-auto-prompt"
        ], at: NSHomeDirectory(), timeout: .seconds(30))
        let credentials = try JSONDecoder().decode(Credentials.self, from: Data(output.stdout.utf8))
        guard !credentials.AccessKeyId.isEmpty, !credentials.SecretAccessKey.isEmpty else {
            throw ProviderError("AWS CLI returned incomplete credentials.")
        }
        return credentials
    }

    func cache(_ credentials: Credentials) {
        let expiration = credentials.Expiration.flatMap { ISO8601DateFormatter().date(from: $0) }
        cached = (credentials, min(Date().addingTimeInterval(300), expiration?.addingTimeInterval(-60) ?? .distantFuture))
    }

    func signed(_ request: URLRequest, region: String) async throws -> URLRequest {
        let credentials: Credentials
        if let cached, cached.until > Date() {
            credentials = cached.credentials
        } else {
            do {
                credentials = try await Self.exportCredentials(profile: profile, executor: executor)
                cache(credentials)
            } catch {
                throw ProviderError("AWS credentials unavailable. Check AWS CLI v2 and sign in to the selected profile again.")
            }
        }
        return try Self.sign(request, credentials: credentials, region: region, date: Date())
    }

    /// The Claude Platform paths contain only unreserved IDs. CloudConnection already
    /// sorts and percent-encodes query parameters, preserving the exact bytes we sign.
    static func sign(_ request: URLRequest, credentials: Credentials, region: String, date: Date) throws -> URLRequest {
        guard let url = request.url, let host = url.host else { throw ProviderError("Invalid AWS URL.") }
        func hex(_ data: some Sequence<UInt8>) -> String { data.map { String(format: "%02x", $0) }.joined() }
        func mac(_ key: Data, _ text: String) -> Data {
            Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: key)))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let timestamp = formatter.string(from: date)
        let day = String(timestamp.prefix(8))
        let service = "aws-external-anthropic"
        let scope = "\(day)/\(region)/\(service)/aws4_request"
        let digest = hex(SHA256.hash(data: request.httpBody ?? Data()))
        var signed = request
        signed.setValue(timestamp, forHTTPHeaderField: "x-amz-date")
        signed.setValue(digest, forHTTPHeaderField: "x-amz-content-sha256")
        signed.setValue(credentials.SessionToken, forHTTPHeaderField: "x-amz-security-token")
        var headers = ["host":host]
        for (name, value) in signed.allHTTPHeaderFields ?? [:] {
            headers[name.lowercased()] = value.trimmingCharacters(in: .whitespaces)
        }
        let keys = headers.keys.sorted()
        let names = keys.joined(separator: ";")
        let canonicalHeaders = keys.map { "\($0):\(headers[$0] ?? "")\n" }.joined()
        let canonical = [request.httpMethod ?? "GET", url.path, url.query ?? "", canonicalHeaders, names, digest].joined(separator: "\n")
        let input = ["AWS4-HMAC-SHA256", timestamp, scope, hex(SHA256.hash(data: Data(canonical.utf8)))].joined(separator: "\n")
        let key = [day, region, service, "aws4_request"].reduce(Data(("AWS4" + credentials.SecretAccessKey).utf8), mac)
        let authorization = "AWS4-HMAC-SHA256 Credential=\(credentials.AccessKeyId)/\(scope), SignedHeaders=\(names), Signature=\(hex(mac(key, input)))"
        signed.setValue(authorization, forHTTPHeaderField: "Authorization")
        return signed
    }
}
#endif

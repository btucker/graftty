import Foundation
import Testing

/// An ad-hoc signed app bundle whose programs all speak to a helper socket.
struct FakeGrafttyApp {
    let bundle: URL
    var mainExecutable: URL { bundle.appendingPathComponent("Contents/MacOS/Graftty") }
    var commandLineTool: URL { bundle.appendingPathComponent("Contents/Helpers/graftty") }
    var resource: URL { bundle.appendingPathComponent("Contents/Resources/page.html") }

    static func make(in directory: URL, name: String = "Graftty.app", variant: Int = 0) async throws -> Self {
        let app = Self(bundle: directory.appendingPathComponent(name, isDirectory: true))
        let files = FileManager.default
        for file in [app.mainExecutable, app.commandLineTool, app.resource] {
            try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        let source = directory.appendingPathComponent("client-\(variant).c")
        try clientSource.write(to: source, atomically: true, encoding: .utf8)
        try await require("/usr/bin/xcrun", ["clang", "-DVARIANT=\(variant)", source.path, "-o", app.mainExecutable.path])
        try files.copyItem(at: app.mainExecutable, to: app.commandLineTool)
        try Data("<p>page</p>".utf8).write(to: app.resource)
        let info: [String: Any] = ["CFBundleExecutable": "Graftty", "CFBundleIdentifier": "com.graftty.app",
                                   "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.bundle.appendingPathComponent("Contents/Info.plist"))
        try await sign(app.commandLineTool, identifier: "graftty")
        try await sign(app.bundle, identifier: "com.graftty.app")
        return app
    }

    func copy(to url: URL) throws -> Self {
        try FileManager.default.copyItem(at: bundle, to: url)
        return Self(bundle: url)
    }

    static func sign(_ url: URL, identifier: String) async throws {
        try await require("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", identifier, url.path])
    }

    /// Runs one of the bundle's programs and returns what the helper sent it.
    static func run(_ executable: URL, _ arguments: [String], environment: [String: String]? = nil) async throws -> String {
        try await output(of: executable, arguments, environment: environment).text
    }

    private static func require(_ path: String, _ arguments: [String]) async throws {
        let result = try await output(of: URL(fileURLWithPath: path), arguments, environment: nil)
        try #require(result.status == 0, "\(path) \(arguments) failed")
    }

    private static func output(
        of executable: URL, _ arguments: [String], environment: [String: String]?
    ) async throws -> (text: String, status: Int32) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(with: Result {
                    let process = Process()
                    let pipe = Pipe()
                    process.executableURL = executable
                    process.arguments = arguments
                    if let environment { process.environment = environment }
                    process.standardOutput = pipe
                    try process.run()
                    let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
                    process.waitUntilExit()
                    return (String(decoding: data, as: UTF8.self), process.terminationStatus)
                })
            }
        }
    }

    /// Arguments: how to behave, the socket, the request, the program to
    /// turn into and the file by which that program says that it runs.
    private static let clientSource = #"""
    #include <signal.h>
    #include <stddef.h>
    #include <stdio.h>
    #include <stdlib.h>
    #include <string.h>
    #include <sys/socket.h>
    #include <sys/un.h>
    #include <unistd.h>

    int variant = VARIANT;

    static int open_socket(const char *path) {
        char storage[256] = {0};
        struct sockaddr_un *address = (struct sockaddr_un *)storage;
        size_t length = offsetof(struct sockaddr_un, sun_path) + strlen(path) + 1;
        address->sun_family = AF_UNIX;
        address->sun_len = (unsigned char)length;
        strcpy(address->sun_path, path);
        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (connect(fd, (struct sockaddr *)address, (socklen_t)length) != 0) { perror("connect"); exit(1); }
        return fd;
    }

    static void send_line(int fd, const char *text) {
        write(fd, text, strlen(text));
        write(fd, "\n", 1);
    }

    static void print_until_closed(int fd) {
        char buffer[4096];
        ssize_t count;
        while ((count = read(fd, buffer, sizeof buffer)) > 0) fwrite(buffer, 1, (size_t)count, stdout);
        fflush(stdout);
    }

    static void return_greeting(int fd) {
        char byte;
        do {
            if (read(fd, &byte, 1) != 1) return;
            write(fd, &byte, 1);
        } while (byte != '\n');
    }

    static void greet_and_ask(int fd, const char *request) {
        return_greeting(fd);
        send_line(fd, request);
    }

    int main(int argc, char **argv) {
        signal(SIGPIPE, SIG_IGN);
        alarm(60);
        if (argc < 4) {
            if (argc == 2) fclose(fopen(argv[1], "w"));
            sleep(5);
            return 0;
        }
        if (strcmp(argv[1], "ask-through") == 0) {
            int inherited = atoi(argv[2]);
            send_line(inherited, argv[3]);
            print_until_closed(inherited);
            return 0;
        }
        int fd = open_socket(argv[2]);
        if (strcmp(argv[1], "ask") == 0) {
            greet_and_ask(fd, argv[3]);
            print_until_closed(fd);
        } else if (strcmp(argv[1], "ask-at-once") == 0) {
            send_line(fd, argv[3]);
            print_until_closed(fd);
        } else if (strcmp(argv[1], "become") == 0) {
            if (fork() == 0) {
                // Even polling the socket would name this process as the peer,
                // so give the helper time to check the app and greet it.
                for (int tries = 0; access(argv[5], F_OK) != 0 && tries < 300; tries++) usleep(100000);
                sleep(2);
                greet_and_ask(fd, argv[3]);
                print_until_closed(fd);
                return 0;
            }
            execl(argv[4], argv[4], argv[5], NULL);
        } else if (strcmp(argv[1], "ask-then-become") == 0) {
            send_line(fd, "a guess at the greeting");
            send_line(fd, argv[3]);
            execl(argv[4], argv[4], argv[5], NULL);
        } else if (strcmp(argv[1], "greet-then-become") == 0) {
            char number[16];
            snprintf(number, sizeof number, "%d", fd);
            return_greeting(fd);
            execl(argv[4], argv[4], "ask-through", number, argv[3], NULL);
        }
        return 0;
    }
    """#
}

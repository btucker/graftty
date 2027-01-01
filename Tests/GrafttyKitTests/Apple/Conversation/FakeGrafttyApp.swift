import Foundation
import Testing

/// An ad-hoc signed app bundle whose programs all speak to a helper socket.
struct FakeGrafttyApp {
    let bundle: URL
    var mainExecutable: URL { bundle.appendingPathComponent("Contents/MacOS/Graftty") }
    var commandLineTool: URL { bundle.appendingPathComponent("Contents/Helpers/graftty") }
    var resource: URL { bundle.appendingPathComponent("Contents/Resources/page.html") }

    /// Never delete an app that ran. macOS scans it in the background, and when
    /// it vanishes meanwhile, syspolicyd crashes and every program that is
    /// starting hangs. macOS clears this folder itself.
    static func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-app-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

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
    #include <fcntl.h>
    #include <poll.h>
    #include <signal.h>
    #include <stddef.h>
    #include <stdio.h>
    #include <stdlib.h>
    #include <string.h>
    #include <sys/socket.h>
    #include <sys/un.h>
    #include <sys/wait.h>
    #include <unistd.h>

    int variant = VARIANT;

    static int connect_socket(int fd, const char *path) {
        char storage[256] = {0};
        struct sockaddr_un *address = (struct sockaddr_un *)storage;
        size_t length = offsetof(struct sockaddr_un, sun_path) + strlen(path) + 1;
        address->sun_family = AF_UNIX;
        address->sun_len = (unsigned char)length;
        strcpy(address->sun_path, path);
        return connect(fd, (struct sockaddr *)address, (socklen_t)length);
    }

    static int open_socket(const char *path) {
        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (connect_socket(fd, path) != 0) { perror("connect"); exit(1); }
        return fd;
    }

    static int open_second_socket(const char *path) {
        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        fcntl(fd, F_SETFD, FD_CLOEXEC);
        if (connect_socket(fd, path) != 0) { perror("connect again"); exit(1); }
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

    static size_t read_line(int fd, char *line, size_t capacity) {
        size_t length = 0;
        while (length < capacity && read(fd, line + length, 1) == 1 && line[length++] != '\n') {}
        return length;
    }

    static int read_second_path(int fd, const char *path, char *again, size_t capacity) {
        char greeting[128] = {0};
        char folder[256];
        read_line(fd, greeting, sizeof greeting - 1);
        greeting[strcspn(greeting, "\n")] = 0;
        const char *name = strrchr(greeting, ' ');
        if (name == NULL) return 0;
        strlcpy(folder, path, sizeof folder);
        *strrchr(folder, '/') = 0;
        snprintf(again, capacity, "%s/%s", folder, name + 1);
        return 1;
    }

    // Without a greeting, the first connection is all there is to ask on.
    static int connect_again(int fd, const char *path) {
        char again[512];
        return read_second_path(fd, path, again, sizeof again) ? open_second_socket(again) : fd;
    }

    static void greet_and_ask(int fd, const char *path, const char *request) {
        int connection = connect_again(fd, path);
        send_line(connection, request);
        print_until_closed(connection);
    }

    int main(int argc, char **argv) {
        signal(SIGPIPE, SIG_IGN);
        alarm(60);
        if (argc < 4) {
            if (argc == 2) fclose(fopen(argv[1], "w"));
            for (int logs = 0; logs < 10; logs++) {
                usleep(500000);
                send_line(STDERR_FILENO, "a log message");
            }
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
            greet_and_ask(fd, argv[2], argv[3]);
        } else if (strcmp(argv[1], "never-connect-again") == 0) {
            char again[512];
            if (!read_second_path(fd, argv[2], again, sizeof again)) return 1;
            printf(access(again, F_OK) == 0 ? "there, " : "missing, ");
            fflush(stdout);
            print_until_closed(fd);
            for (int tries = 0; access(again, F_OK) == 0 && tries < 200; tries++) usleep(10000);
            printf(access(again, F_OK) == 0 ? "left" : "gone");
        } else if (strcmp(argv[1], "ask-after-child") == 0) {
            char again[512];
            if (!read_second_path(fd, argv[2], again, sizeof again)) return 1;
            pid_t child = fork();
            if (child == 0) {
                alarm(60); // A fork clears it.
                int connection = open_second_socket(again);
                send_line(connection, "from the child");
                print_until_closed(connection);
                return 0;
            }
            waitpid(child, NULL, 0);
            int connection = open_second_socket(again);
            send_line(connection, argv[3]);
            print_until_closed(connection);
        } else if (strcmp(argv[1], "ask-at-once") == 0) {
            send_line(fd, argv[3]);
            print_until_closed(fd);
        } else if (strcmp(argv[1], "become") == 0) {
            if (fork() == 0) {
                // Even polling the socket would name this process as the peer,
                // so give the helper time to check the app and greet it.
                for (int tries = 0; access(argv[5], F_OK) != 0 && tries < 300; tries++) usleep(100000);
                sleep(2);
                greet_and_ask(fd, argv[2], argv[3]);
                return 0;
            }
            execl(argv[4], argv[4], argv[5], NULL);
        } else if (strcmp(argv[1], "become-and-log") == 0) {
            pid_t app = getpid();
            if (fork() == 0) {
                alarm(60); // A fork clears it.
                while (access(argv[5], F_OK) != 0) usleep(1000);
                // The app must log right after the request, and never before it.
                kill(app, SIGSTOP);
                sleep(2);
                char message[512];
                struct pollfd greeting = {fd, POLLIN, 0};
                size_t length = poll(&greeting, 1, 30000) == 1 ? read_line(fd, message, 128) : 0;
                length += (size_t)snprintf(message + length, sizeof message - length, "%s\n", argv[3]);
                write(fd, message, length);
                kill(app, SIGCONT);
                print_until_closed(fd);
                return 0;
            }
            dup2(fd, STDERR_FILENO);
            execl(argv[4], argv[4], argv[5], NULL);
        } else if (strcmp(argv[1], "become-and-log-to-the-second") == 0) {
            pid_t app = getpid();
            int second = socket(AF_UNIX, SOCK_STREAM, 0);
            if (fork() == 0) {
                alarm(60); // A fork clears it.
                fcntl(second, F_SETFD, FD_CLOEXEC); // Marks only this process's descriptor.
                while (access(argv[5], F_OK) != 0) usleep(1000);
                // The app must log right after the request, and never before it.
                kill(app, SIGSTOP);
                sleep(2);
                char again[512];
                if (read_second_path(fd, argv[2], again, sizeof again)) {
                    // Others in the queue give the app time to log.
                    for (int others = 0; others < 12; others++) connect_socket(socket(AF_UNIX, SOCK_STREAM, 0), again);
                    connect_socket(second, again);
                    send_line(second, argv[3]);
                }
                kill(app, SIGCONT);
                print_until_closed(second);
                return 0;
            }
            dup2(second, STDERR_FILENO);
            execl(argv[4], argv[4], argv[5], NULL);
        } else if (strcmp(argv[1], "ask-then-become") == 0) {
            send_line(fd, "a guess at the greeting");
            send_line(fd, argv[3]);
            execl(argv[4], argv[4], argv[5], NULL);
        } else if (strcmp(argv[1], "greet-then-become") == 0) {
            char number[16];
            char byte;
            int connection = connect_again(fd, argv[2]);
            // The helper closes the first connection when it accepts the second.
            while (read(fd, &byte, 1) > 0) {}
            fcntl(connection, F_SETFD, 0);
            snprintf(number, sizeof number, "%d", connection);
            execl(argv[4], argv[4], "ask-through", number, argv[3], NULL);
        }
        return 0;
    }
    """#
}

#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <poll.h>
#include <unistd.h>
#include <atomic>
#include <thread>
#include <cassert>
#include <cstring>

// All test traffic stays on loopback. No Iris or Snapchat server is contacted.
class LoopbackServer {
    int listener = -1;
    std::atomic<bool> running{true};
    std::thread worker;
public:
    std::atomic<unsigned> accepted{0};
    uint16_t port = 0;
    LoopbackServer() {
        listener = socket(AF_INET, SOCK_STREAM, 0);
        assert(listener >= 0);
        sockaddr_in address{};
        address.sin_family = AF_INET;
        address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        assert(bind(listener, reinterpret_cast<sockaddr *>(&address), sizeof(address)) == 0);
        socklen_t size = sizeof(address);
        assert(getsockname(listener, reinterpret_cast<sockaddr *>(&address), &size) == 0);
        port = ntohs(address.sin_port);
        assert(listen(listener, 16) == 0);
        worker = std::thread([this] {
            while (running.load()) {
                pollfd descriptor{listener, POLLIN, 0};
                if (poll(&descriptor, 1, 100) <= 0) continue;
                int client = accept(listener, nullptr, nullptr);
                if (client < 0) continue;
                accepted.fetch_add(1);
                int noSignal = 1;
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, sizeof(noSignal));
                pollfd readable{client, POLLIN, 0};
                if (poll(&readable, 1, 2000) > 0) {
                    char request[8192];
                    (void)recv(client, request, sizeof(request), 0);
                    const char response[] = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK";
                    size_t offset = 0;
                    while (offset < sizeof(response) - 1) {
                        ssize_t sent = send(client, response + offset, sizeof(response) - 1 - offset, 0);
                        if (sent <= 0) break;
                        offset += static_cast<size_t>(sent);
                    }
                }
                close(client);
            }
        });
    }
    ~LoopbackServer() {
        running.store(false);
        worker.join();
        close(listener);
    }
};

@interface IRNetworkDelegate : NSObject <NSURLSessionTaskDelegate>
@property(nonatomic, strong) dispatch_semaphore_t done;
@property(nonatomic, strong) NSError *error;
@property(nonatomic) unsigned completions;
@end
@implementation IRNetworkDelegate
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    self.error = error;
    self.completions += 1;
    dispatch_semaphore_signal(self.done);
}
@end

static void CheckRequest(NSURLSession *session, NSURL *url, bool requestArgument, bool expectCancel) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block unsigned completions = 0;
    void (^completion)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *response, NSError *error) {
        ++completions;
        if (expectCancel) {
            assert([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled);
            assert(data.length == 0 && !response);
        } else {
            assert(!error && [(NSHTTPURLResponse *)response statusCode] == 200);
            assert(data.length == 2);
        }
        dispatch_semaphore_signal(done);
    };
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"POST";
    request.HTTPBody = [@"fixture body" dataUsingEncoding:NSUTF8StringEncoding];
    NSURLSessionDataTask *task = requestArgument ?
        [session dataTaskWithRequest:request completionHandler:completion] :
        [session dataTaskWithURL:url completionHandler:completion];
    assert(task);
    [task resume];
    assert(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) == 0);
    assert(completions == 1);
}

static void CheckDelegateRequest(NSURL *url, bool requestArgument, bool expectCancel) {
    IRNetworkDelegate *delegate = [IRNetworkDelegate new];
    delegate.done = dispatch_semaphore_create(0);
    NSURLSession *session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]
        delegate:delegate delegateQueue:nil];
    NSURLSessionDataTask *task = requestArgument ? [session dataTaskWithRequest:[NSURLRequest requestWithURL:url]] :
        [session dataTaskWithURL:url];
    [task resume];
    assert(dispatch_semaphore_wait(delegate.done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) == 0);
    assert(delegate.completions == 1);
    if (expectCancel)
        assert([delegate.error.domain isEqualToString:NSURLErrorDomain] && delegate.error.code == NSURLErrorCancelled);
    else assert(!delegate.error);
    [session finishTasksAndInvalidate];
}

void TestIrisNetworkBlocker(bool expectBlocked) {
    LoopbackServer server;
    NSURL *target = [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%u/api/internal/argos", server.port]];
    NSURL *allowed = [NSURL URLWithString:[NSString stringWithFormat:@"http://localhost:%u/unrelated", server.port]];
    NSURLSession *shared = [NSURLSession sharedSession];
    NSURLSession *ephemeral = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]];
    CheckRequest(shared, target, true, expectBlocked);
    CheckRequest(ephemeral, target, false, expectBlocked);
    CheckDelegateRequest(target, true, expectBlocked);
    CheckDelegateRequest(target, false, expectBlocked);
    unsigned targetConnections = server.accepted.load();
    assert(targetConnections == (expectBlocked ? 0U : 4U));
    CheckRequest(ephemeral, allowed, true, false);
    assert(server.accepted.load() == targetConnections + 1);
    [ephemeral finishTasksAndInvalidate];
    puts(expectBlocked ?
        "PASS: four data-task factories cancelled, zero target TCP connections, exactly-once completions, unrelated host passed" :
        "PASS: stopped/rejected blocker permits original requests and callbacks");
}

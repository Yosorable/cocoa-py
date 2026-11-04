#include <Python.h>

// Exercise the production waits, delegates and lifetime observer without
// presenting a library window or accessing a user's photos.
#define CocoaPyPhotoPickerDelegate CocoaPyTestPhotoPickerDelegate
#define CocoaPyPhotoPickerLifetime CocoaPyTestPhotoPickerLifetime
#define PyInit__photos PyInit__photos_test_backend
#define registerPhotosModule registerTestPhotosModule
#include "../../native/photos/PhotosModule.mm"

@interface CocoaPyTestPicker : NSObject
@property(nonatomic, weak) id delegate;
@end
@implementation CocoaPyTestPicker
@end

@interface CocoaPyTestPickerWindow : NSObject
@property(nonatomic, weak) id delegate;
@property(nonatomic, strong) CocoaPyTestPicker *contentViewController;
- (void)orderOut:(id)sender;
- (void)close;
@end
@implementation CocoaPyTestPickerWindow
- (void)orderOut:(id)sender {}
- (void)close { self.contentViewController = nil; }
@end

@interface CocoaPyTestPhotoProvider : NSItemProvider
@property(nonatomic, copy) void (^pendingLoad)(NSURL *, NSError *);
@end
@implementation CocoaPyTestPhotoProvider
- (BOOL)hasItemConformingToTypeIdentifier:(NSString *)identifier {
    return [identifier isEqualToString:UTTypeImage.identifier];
}
- (NSProgress *)loadFileRepresentationForTypeIdentifier:(NSString *)identifier
                                     completionHandler:(void (^)(NSURL *, NSError *))completion {
    self.pendingLoad = completion;
    return [NSProgress progressWithTotalUnitCount:1];
}
@end
@interface CocoaPyTestPhotoResult : NSObject
@property(nonatomic, strong) NSItemProvider *itemProvider;
@end
@implementation CocoaPyTestPhotoResult
@end

@interface CocoaPyTestPhotoSession : NSObject
@property(nonatomic, strong) CocoaPyPhotoPickerDelegate *delegate;
@property(nonatomic, strong) dispatch_semaphore_t signal;
@property(nonatomic, strong) NSArray<NSDictionary *> *results;
@property(nonatomic, copy) NSString *error;
@property(nonatomic) BOOL cancelled;
@property(nonatomic) NSUInteger completions;
@end
@implementation CocoaPyTestPhotoSession
@end

static NSHashTable<CocoaPyTestPhotoSession *> *sessions;
static CocoaPyTestPhotoProvider *pendingProvider;
static const char *capsuleName = "photos.test.session";

static CocoaPyTestPhotoSession *getSession(PyObject *capsule) {
    return (__bridge CocoaPyTestPhotoSession *)PyCapsule_GetPointer(capsule, capsuleName);
}
static void destroySession(PyObject *capsule) {
    CocoaPyTestPhotoSession *session = CFBridgingRelease(PyCapsule_GetPointer(capsule, capsuleName));
    CocoaPyPhotoPickerDelegate *delegate = session.delegate;
    if (NSThread.isMainThread) [delegate cancel];
    else dispatch_async(dispatch_get_main_queue(), ^{ [delegate cancel]; });
}
static PyObject *create(PyObject *, PyObject *) {
    @autoreleasepool {
        CocoaPyTestPhotoSession *session = [CocoaPyTestPhotoSession new];
        session.signal = dispatch_semaphore_create(0);
        __weak CocoaPyTestPhotoSession *weakSession = session;
        session.delegate = [[CocoaPyPhotoPickerDelegate alloc] initWithAllowImages:YES allowVideos:NO
            completion:^(NSArray<NSDictionary *> *results, NSString *error, BOOL cancelled) {
                CocoaPyTestPhotoSession *finished = weakSession;
                if (!finished) return;
                @synchronized (finished) {
                    finished.results = results;
                    finished.error = error;
                    finished.cancelled = cancelled;
                    finished.completions++;
                }
                dispatch_semaphore_signal(finished.signal);
            }];
        CocoaPyTestPicker *picker = [CocoaPyTestPicker new];
        session.delegate.picker = (PHPickerViewController *)picker;
        picker.delegate = session.delegate;
        CocoaPyObservePhotoPicker((PHPickerViewController *)picker, session.delegate);
        CocoaPyTestPickerWindow *window = [CocoaPyTestPickerWindow new];
        window.contentViewController = picker;
        session.delegate.presentationWindow = (NSWindow *)window;
        if (!sessions) sessions = [NSHashTable weakObjectsHashTable];
        [sessions addObject:session];
        void *pointer = (__bridge_retained void *)session;
        PyObject *capsule = PyCapsule_New(pointer, capsuleName, destroySession);
        if (!capsule) CFRelease(pointer);
        return capsule;
    }
}
static PyObject *action(PyObject *, PyObject *args) {
    PyObject *capsule; const char *action;
    if (!PyArg_ParseTuple(args, "Os", &capsule, &action)) return nullptr;
    CocoaPyTestPhotoSession *session = getSession(capsule);
    if (!session) return nullptr;
    @autoreleasepool {
        CocoaPyPhotoPickerDelegate *delegate = session.delegate;
        if (!strcmp(action, "cancel")) {
            [delegate picker:delegate.picker didFinishPicking:@[]];
        } else if (!strcmp(action, "disappear")) {
            [delegate.presentationWindow close];
        } else if (!strcmp(action, "error")) {
            [delegate dismissPicker];
            [delegate finishWithResults:nil errorMessage:@"Test presentation failure" cancelled:NO];
        } else if (!strcmp(action, "select")) {
            pendingProvider = [CocoaPyTestPhotoProvider new];
            pendingProvider.suggestedName = @"cocoa-py-test-photo";
            CocoaPyTestPhotoResult *result = [CocoaPyTestPhotoResult new];
            result.itemProvider = pendingProvider;
            [delegate picker:delegate.picker didFinishPicking:(NSArray<PHPickerResult *> *)@[result]];
        } else {
            PyErr_SetString(PyExc_ValueError, "Unknown photo test action"); return nullptr;
        }
    }
    Py_RETURN_NONE;
}
static PyObject *wait_for_completion(PyObject *, PyObject *args) {
    PyObject *capsule;
    double timeout;
    if (!PyArg_ParseTuple(args, "Od", &capsule, &timeout)) return nullptr;
    CocoaPyTestPhotoSession *session = getSession(capsule);
    if (!session) return nullptr;
    bool finished = false;
    @autoreleasepool {
        Py_BEGIN_ALLOW_THREADS
        finished = CocoaPyWaitSemaphore(session.signal, timeout);
        Py_END_ALLOW_THREADS
    }
    return PyBool_FromLong(finished);
}
static PyObject *snapshot(PyObject *, PyObject *capsule) {
    CocoaPyTestPhotoSession *session = getSession(capsule);
    if (!session) return nullptr;
    @autoreleasepool {
        @synchronized (session) {
            PyObject *results = PyList_New(session.results.count);
            if (!results) return nullptr;
            for (NSUInteger index = 0; index < session.results.count; index++) {
                PyObject *entry = entryToPyDict(session.results[index]);
                if (!entry) { Py_DECREF(results); return nullptr; }
                PyList_SET_ITEM(results, index, entry);
            }
            return Py_BuildValue("{s:n,s:O,s:N,s:z}", "completions", (Py_ssize_t)session.completions,
                                 "cancelled", session.cancelled ? Py_True : Py_False,
                                 "results", results, "error", session.error.UTF8String);
        }
    }
}
static PyObject *pump(PyObject *, PyObject *) {
    @autoreleasepool {
        Py_BEGIN_ALLOW_THREADS
        CocoaPyWaitSemaphore(dispatch_semaphore_create(0), 0.01);
        Py_END_ALLOW_THREADS
    }
    Py_RETURN_NONE;
}
static PyObject *finish_load(PyObject *, PyObject *value) {
    const char *path = PyUnicode_AsUTF8(value);
    if (!path) return nullptr;
    @autoreleasepool {
        void (^completion)(NSURL *, NSError *) = pendingProvider.pendingLoad;
        pendingProvider.pendingLoad = nil;
        pendingProvider = nil;
        if (!completion) { PyErr_SetString(PyExc_AssertionError, "No pending image load"); return nullptr; }
        completion([NSURL fileURLWithPath:@(path)], nil);
    }
    Py_RETURN_NONE;
}
static PyObject *counts(PyObject *, PyObject *) {
    @autoreleasepool { return PyLong_FromSize_t(sessions.allObjects.count); }
}
static PyMethodDef methods[] = {
    {"create", create, METH_NOARGS, nullptr},
    {"action", action, METH_VARARGS, nullptr},
    {"wait", wait_for_completion, METH_VARARGS, nullptr},
    {"snapshot", snapshot, METH_O, nullptr},
    {"pump", pump, METH_NOARGS, nullptr},
    {"finish_load", finish_load, METH_O, nullptr},
    {"counts", counts, METH_NOARGS, nullptr},
    {nullptr, nullptr, 0, nullptr},
};
static PyModuleDef module = {PyModuleDef_HEAD_INIT, "_photos_fixture", nullptr, -1, methods};
PyMODINIT_FUNC PyInit__photos_fixture() { return PyModule_Create(&module); }

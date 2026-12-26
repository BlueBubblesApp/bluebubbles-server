//  BBTypedStreamShim
//  An exception barrier around NSUnarchiver, for the TESTS. Nothing that ships links it.
//
//  The server reads `typedstream` with `TypedStreamReader`, because NSUnarchiver instantiates
//  whatever class an archive names and a message is a stranger's input. NSUnarchiver stays
//  here as the reference that reader is held to: the tests decode the same bytes both ways
//  and require one answer (`TypedStreamReaderTests`, and `TypedStreamCensusTests` over a
//  whole chat.db).
//
//  The barrier is why this is Objective-C. On a truncated or malformed archive NSUnarchiver
//  raises `NSArchiverArchiveInconsistency`, which Swift cannot catch (measured: a 13-byte
//  truncation aborts with SIGABRT), and a live chat.db has torn rows: without @try/@catch one
//  of them would end the test run. It is deliberately the thinnest possible wrapper: no
//  parsing, no policy. `nothing-ships-nsunarchiver` in the package-graph check keeps it out
//  of every product.

#ifndef BB_TYPEDSTREAM_SHIM_H
#define BB_TYPEDSTREAM_SHIM_H

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Error domain for failures originating in this shim.
extern NSString *const BBTypedStreamErrorDomain;

typedef NS_ENUM(NSInteger, BBTypedStreamErrorCode) {
    /// NSUnarchiver raised. `userInfo[NSLocalizedFailureReasonErrorKey]` carries its reason.
    BBTypedStreamErrorCodeArchiveInconsistent = 1,
    /// It returned an object, but not a string-shaped one.
    BBTypedStreamErrorCodeUnexpectedRootObject = 2,
    /// It returned nil without raising.
    BBTypedStreamErrorCodeEmptyArchive = 3,
    /// NSUnarchiver is not present on this system.
    BBTypedStreamErrorCodeUnavailable = 4
};

/// Decodes a `typedstream` archive into its attributed string.
///
/// Returns nil and populates `error` on any failure, including one that would otherwise have
/// terminated the process.
NSAttributedString *_Nullable BBUnarchiveAttributedString(NSData *data, NSError *_Nullable *_Nullable error);

/// Whether NSUnarchiver exists on this system.
///
/// It has been deprecated since macOS 10.13 and is still present as of macOS 26, but a
/// deprecated API is one that can be removed. Checked at runtime so its removal degrades to a
/// reported failure rather than a launch-time crash.
BOOL BBTypedStreamUnarchiverIsAvailable(void);

NS_ASSUME_NONNULL_END

#endif

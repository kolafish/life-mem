#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Synchronous, called only by the model worker. Returns an error message on failure.
FOUNDATION_EXPORT NSString * _Nullable LMGenerateText(NSString *path, NSString *question,
                                                       BOOL (^NS_NOESCAPE cancelled)(void),
                                                       void (^NS_NOESCAPE update)(NSString *text));

NS_ASSUME_NONNULL_END

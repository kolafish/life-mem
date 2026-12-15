#import "MiniCPM.h"

#if !TARGET_OS_SIMULATOR
#include <llama.h>
#include <memory>
#include <string>
#include <vector>

#if TARGET_OS_IOS
#include <os/proc.h>
#endif

namespace {
template <typename T, void (*release)(T *)>
using Owner = std::unique_ptr<T, decltype(release)>;

NSString *generate(NSString *path, NSString *question, BOOL (^NS_NOESCAPE cancelled)(void), void (^NS_NOESCAPE update)(NSString *)) {
    if (cancelled()) return nil;
#if TARGET_OS_IOS
    if (os_proc_available_memory() < 850LL * 1024 * 1024) {
        return @"当前可用内存不足，请稍后再试。";
    }
#endif
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        llama_log_set([](ggml_log_level, const char *, void *) {}, nullptr);
        llama_backend_init();
    });

    // Fastest mode keeps the experts in the mapped model. No streaming slot bank.
    auto options = llama_model_default_params();
    options.n_gpu_layers = 999;
    options.use_mmap = true;
    options.moe_slot_bank = 0;
    options.moe_expert_predictor = false;
    options.progress_callback_user_data = (__bridge void *)cancelled;
    options.progress_callback = [](float, void *opaque) {
        return !((__bridge BOOL (^)(void))opaque)();
    };
    if (cancelled()) return nil;
    Owner<llama_model, llama_model_free> model(
        llama_model_load_from_file(path.fileSystemRepresentation, options), llama_model_free);
    if (cancelled()) return nil;
    if (!model) return @"模型加载失败，请重新导入模型后再试。";

    const llama_vocab *vocab = llama_model_get_vocab(model.get());
    // MiniCPM5 ChatML, single turn, thinking disabled. Treat user input as plain text.
    constexpr int contextSize = 8192;
    constexpr int outputLimit = 512;
    std::vector<llama_token> tokens(contextSize - outputLimit);
    int count = 0;
    auto append = [&](const std::string &text, bool special) {
        int n = llama_tokenize(vocab, text.data(), (int)text.size(), tokens.data() + count,
                               (int)tokens.size() - count, false, special);
        if (n <= 0) return false;
        count += n;
        return true;
    };
    if (!append("<s><|im_start|>user\n", true) ||
        !append(std::string(question.UTF8String, [question lengthOfBytesUsingEncoding:NSUTF8StringEncoding]), false) ||
        !append("<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n", true)) {
        return @"问题太长，请缩短后再试。";
    }

    auto params = llama_context_default_params();
    params.n_ctx = contextSize;
    params.n_batch = 2048;
    params.n_ubatch = 512;
    params.n_threads = params.n_threads_batch = 4;
    if (cancelled()) return nil;
    Owner<llama_context, llama_free> context(llama_init_from_model(model.get(), params), llama_free);
    if (!context) return @"无法分配推理内存，请稍后再试。";
    // Return to the cancellation check between small Metal submissions during prefill.
    constexpr int prefillStep = 256;
    for (int offset = 0; offset < count; offset += prefillStep) {
        int batchSize = std::min(count - offset, prefillStep);
        if (cancelled()) return nil;
        if (llama_decode(context.get(), llama_batch_get_one(tokens.data() + offset, batchSize)) != 0) {
            return @"无法处理问题，请缩短后再试。";
        }
    }

    Owner<llama_sampler, llama_sampler_free> sampler(
        llama_sampler_chain_init(llama_sampler_chain_default_params()), llama_sampler_free);
    llama_sampler_chain_add(sampler.get(), llama_sampler_init_top_p(0.95f, 1));
    llama_sampler_chain_add(sampler.get(), llama_sampler_init_temp(1.0f));
    llama_sampler_chain_add(sampler.get(), llama_sampler_init_dist(LLAMA_DEFAULT_SEED));
    std::string bytes;
    NSString *answer = @"";
    CFTimeInterval lastUpdate = 0;
    for (int i = 0; i < outputLimit; ++i) {
        if (cancelled()) return nil;
        llama_token token = llama_sampler_sample(sampler.get(), context.get(), -1);
        if (llama_vocab_is_eog(vocab, token)) break;
        char piece[1024];
        int length = llama_token_to_piece(vocab, token, piece, sizeof(piece), 0, false);
        if (length < 0) return @"无法读取模型输出，请重试。";
        bytes.append(piece, length);
        // A UTF-8 character can span several tokens. Publish only complete strings.
        @autoreleasepool {
            NSString *text = [[NSString alloc] initWithBytes:bytes.data() length:bytes.size()
                                                    encoding:NSUTF8StringEncoding];
            if (text.length) {
                answer = text;
                CFTimeInterval now = CFAbsoluteTimeGetCurrent();
                if (now - lastUpdate >= 0.1) {
                    update(answer);
                    lastUpdate = now;
                }
            }
        }
        if (cancelled()) return nil;
        if (i + 1 < outputLimit && llama_decode(context.get(), llama_batch_get_one(&token, 1)) != 0) {
            return @"生成中断，请重试。";
        }
    }
    if (!answer.length) return @"没有生成文字，请换个问题再试。";
    update(answer);
    return nil;
}
} // namespace
#endif

NSString *LMGenerateText(NSString *path, NSString *question, BOOL (^NS_NOESCAPE cancelled)(void), void (^NS_NOESCAPE update)(NSString *)) {
#if TARGET_OS_SIMULATOR
    return @"请在支持的 iPhone 上试用。";
#else
    try {
        return generate(path, question, cancelled, update);
    } catch (...) {
        return @"本机推理失败，请稍后重试。";
    }
#endif
}

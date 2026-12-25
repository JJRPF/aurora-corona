/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
 * GH-11 (60 fps): what does it cost a tile GPU when a draw reads the attachment it renders into at its own pixel?
 * Same work, different ways (see MODES): no read, the sampled feedback loop the way metal2vulkan does it (the rendering is ended and resumed
 * at the first reading draw / the layout is moved before the rendering begins), and input attachments through dynamicRenderingLocalRead.
 *   bench [WIDTH HEIGHT PASSES DRAWS FRAMES]   default 2560 1470 6 8 200; prints GPU ms per frame, per mode, over three interleaved rounds.
 * Build: see build.sh (glslc for the shaders, VULKAN_HEADERS for vulkan_core.h of 1.4). */
#include <vulkan/vulkan.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define CK(x) do { VkResult r_ = (x); if (r_ < 0) { fprintf(stderr, "%s:%d %s = %d\n", __FILE__, __LINE__, #x, r_); exit(1); } } while (0)

enum { M_NOREAD, M_LOOP_INTERRUPT, M_LOOP_PREEMPT, M_LOOP_GENERAL, M_LR, M_LR_HOME, M_RP, M_COUNT };
static const char *MODES[] = { "no read (floor)", "feedback loop, rendering interrupted (now)", "feedback loop, layout moved before the rendering",
    "feedback loop, image kept in general", "local read input attachment, layout moved around the pass", "local read input attachment, image kept in the local read layout",
    "render pass object, input attachment in GENERAL (the no-loop path of m2v)" };

static VkDevice dev; static VkPhysicalDevice phys;
static uint32_t *load(const char *p, size_t *n) { FILE *f = fopen(p, "rb"); if (!f) { perror(p); exit(1); } fseek(f, 0, SEEK_END); *n = ftell(f); rewind(f); uint32_t *b = malloc(*n); fread(b, 1, *n, f); fclose(f); return b; }
static VkShaderModule shader(const char *p) { size_t n; uint32_t *c = load(p, &n); VkShaderModuleCreateInfo ci = { VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, 0, 0, n, c }; VkShaderModule m; CK(vkCreateShaderModule(dev, &ci, 0, &m)); return m; }
static uint32_t memtype(uint32_t bits, VkMemoryPropertyFlags want) { VkPhysicalDeviceMemoryProperties p; vkGetPhysicalDeviceMemoryProperties(phys, &p); for (uint32_t i = 0; i < p.memoryTypeCount; i++) if ((bits & (1u << i)) && (p.memoryTypes[i].propertyFlags & want) == want) return i; exit(2); }

int main(int argc, char **argv) {
    uint32_t W = argc > 1 ? atoi(argv[1]) : 2560, H = argc > 2 ? atoi(argv[2]) : 1470, PASSES = argc > 3 ? atoi(argv[3]) : 6, DRAWS = argc > 4 ? atoi(argv[4]) : 8, FRAMES = argc > 5 ? atoi(argv[5]) : 200;
    VkApplicationInfo ai = { VK_STRUCTURE_TYPE_APPLICATION_INFO, 0, "lrbench", 1, 0, 0, VK_API_VERSION_1_3 };
    VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, 0, 0, &ai };
    VkInstance inst; CK(vkCreateInstance(&ici, 0, &inst));
    uint32_t n = 1; CK(vkEnumeratePhysicalDevices(inst, &n, &phys));
    VkPhysicalDeviceProperties props; vkGetPhysicalDeviceProperties(phys, &props); printf("device %s, %ux%u RGBA16F, %u passes x %u draws, %u frames\n", props.deviceName, W, H, PASSES, DRAWS, FRAMES);
    const char *exts[] = { VK_KHR_DYNAMIC_RENDERING_LOCAL_READ_EXTENSION_NAME, VK_EXT_ATTACHMENT_FEEDBACK_LOOP_LAYOUT_EXTENSION_NAME, VK_EXT_ATTACHMENT_FEEDBACK_LOOP_DYNAMIC_STATE_EXTENSION_NAME };
    VkPhysicalDeviceAttachmentFeedbackLoopDynamicStateFeaturesEXT dyn = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ATTACHMENT_FEEDBACK_LOOP_DYNAMIC_STATE_FEATURES_EXT, 0, 1 };
    VkPhysicalDeviceAttachmentFeedbackLoopLayoutFeaturesEXT fl = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ATTACHMENT_FEEDBACK_LOOP_LAYOUT_FEATURES_EXT, &dyn, 1 };
    VkPhysicalDeviceDynamicRenderingLocalReadFeatures lr = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DYNAMIC_RENDERING_LOCAL_READ_FEATURES, &fl, 1 };
    VkPhysicalDeviceVulkan12Features f12 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES, .pNext = &lr };
    VkPhysicalDeviceVulkan13Features f13 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES, .pNext = &f12, .synchronization2 = 1, .dynamicRendering = 1 };
    float prio = 1; VkDeviceQueueCreateInfo qci = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, 0, 0, 0, 1, &prio };
    VkDeviceCreateInfo dci = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, &f13, 0, 1, &qci, 0, 0, 3, exts };
    CK(vkCreateDevice(phys, &dci, 0, &dev)); VkQueue q; vkGetDeviceQueue(dev, 0, 0, &q);
    PFN_vkCmdSetAttachmentFeedbackLoopEnableEXT setLoop = (PFN_vkCmdSetAttachmentFeedbackLoopEnableEXT)vkGetDeviceProcAddr(dev, "vkCmdSetAttachmentFeedbackLoopEnableEXT");
    float period = props.limits.timestampPeriod;

    VkImageCreateInfo ii = { VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, 0, 0, VK_IMAGE_TYPE_2D, VK_FORMAT_R16G16B16A16_SFLOAT, { W, H, 1 }, 1, 1, VK_SAMPLE_COUNT_1_BIT, VK_IMAGE_TILING_OPTIMAL,
        VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT | VK_IMAGE_USAGE_ATTACHMENT_FEEDBACK_LOOP_BIT_EXT, VK_SHARING_MODE_EXCLUSIVE, 0, 0, VK_IMAGE_LAYOUT_UNDEFINED };
    VkImage img; CK(vkCreateImage(dev, &ii, 0, &img)); VkMemoryRequirements mr; vkGetImageMemoryRequirements(dev, img, &mr);
    VkMemoryAllocateInfo mai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, 0, mr.size, memtype(mr.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) };
    VkDeviceMemory mem; CK(vkAllocateMemory(dev, &mai, 0, &mem)); CK(vkBindImageMemory(dev, img, mem, 0));
    VkImageViewCreateInfo vi = { VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, 0, 0, img, VK_IMAGE_VIEW_TYPE_2D, ii.format, {0,0,0,0}, { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } };
    VkImageView view; CK(vkCreateImageView(dev, &vi, 0, &view));

    /* descriptors: set 0 binding 0 = sampled image (loop modes) or input attachment (local read) */
    VkDescriptorType types[2] = { VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, VK_DESCRIPTOR_TYPE_INPUT_ATTACHMENT };
    VkDescriptorSetLayout dsl[2]; VkPipelineLayout pl[2]; VkDescriptorSet ds[2];
    VkDescriptorPoolSize psz[2] = { { VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, 1 }, { VK_DESCRIPTOR_TYPE_INPUT_ATTACHMENT, 1 } };
    VkDescriptorPoolCreateInfo dpi = { VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, 0, 0, 2, 2, psz }; VkDescriptorPool dp; CK(vkCreateDescriptorPool(dev, &dpi, 0, &dp));
    for (int i = 0; i < 2; i++) {
        VkDescriptorSetLayoutBinding b = { 0, types[i], 1, VK_SHADER_STAGE_FRAGMENT_BIT };
        VkDescriptorSetLayoutCreateInfo li = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, 0, 0, 1, &b }; CK(vkCreateDescriptorSetLayout(dev, &li, 0, &dsl[i]));
        VkPipelineLayoutCreateInfo pli = { VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, 0, 0, 1, &dsl[i] }; CK(vkCreatePipelineLayout(dev, &pli, 0, &pl[i]));
        VkDescriptorSetAllocateInfo ai2 = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, 0, dp, 1, &dsl[i] }; CK(vkAllocateDescriptorSets(dev, &ai2, &ds[i]));
    }
    /* layouts the image is read in, per descriptor set: [0] the loop modes (feedback loop layout, or general), [1] local read. One set per layout used. */
    VkDescriptorSet dsLoop[2], dsGeneral; VkDescriptorSetLayout dl0 = dsl[0];
    /* descriptors that name different layouts need their own sets */
    VkDescriptorSetAllocateInfo a3 = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, 0, dp, 0, &dl0 };
    (void)dsLoop; (void)dsGeneral; (void)a3;
    VkDescriptorImageInfo di0 = { 0, view, VK_IMAGE_LAYOUT_ATTACHMENT_FEEDBACK_LOOP_OPTIMAL_EXT }, di1 = { 0, view, VK_IMAGE_LAYOUT_RENDERING_LOCAL_READ };
    VkWriteDescriptorSet w[2] = { { VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, 0, ds[0], 0, 0, 1, types[0], &di0 }, { VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, 0, ds[1], 0, 0, 1, types[1], &di1 } };
    vkUpdateDescriptorSets(dev, 2, w, 0, 0);
    /* a second sampled set for the general layout */
    VkDescriptorPoolCreateInfo dpi2 = { VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, 0, 0, 1, 1, psz }; VkDescriptorPool dp2; CK(vkCreateDescriptorPool(dev, &dpi2, 0, &dp2));
    VkDescriptorSetAllocateInfo a4 = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, 0, dp2, 1, &dsl[0] }; VkDescriptorSet dsGen; CK(vkAllocateDescriptorSets(dev, &a4, &dsGen));
    VkDescriptorImageInfo di2 = { 0, view, VK_IMAGE_LAYOUT_GENERAL }; VkWriteDescriptorSet w2 = { VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, 0, dsGen, 0, 0, 1, types[0], &di2 }; vkUpdateDescriptorSets(dev, 1, &w2, 0, 0);

    VkShaderModule vs = shader("quad.vert.spv"), fsNone = shader("none.frag.spv"), fsLoop = shader("loop.frag.spv"), fsLR = shader("lr.frag.spv");
    VkFormat cf = ii.format; uint32_t inputIndex = 0;
    VkRenderingInputAttachmentIndexInfo ria = { VK_STRUCTURE_TYPE_RENDERING_INPUT_ATTACHMENT_INDEX_INFO, 0, 1, &inputIndex, 0, 0 };
    VkPipeline pipes[3]; /* none, loop, local read */
    for (int k = 0; k < 3; k++) {
        VkPipelineRenderingCreateInfo rc = { VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO, k == 2 ? (void *)&ria : 0, 0, 1, &cf };
        VkPipelineShaderStageCreateInfo st[2] = { { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, 0, 0, VK_SHADER_STAGE_VERTEX_BIT, vs, "main" }, { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, 0, 0, VK_SHADER_STAGE_FRAGMENT_BIT, k == 0 ? fsNone : k == 1 ? fsLoop : fsLR, "main" } };
        VkPipelineVertexInputStateCreateInfo vin = { VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO };
        VkPipelineInputAssemblyStateCreateInfo ia = { VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, 0, 0, VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
        VkPipelineViewportStateCreateInfo vp = { VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, 0, 0, 1, 0, 1, 0 };
        VkPipelineRasterizationStateCreateInfo rs = { VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, 0, 0, 0, 0, VK_POLYGON_MODE_FILL, VK_CULL_MODE_NONE, VK_FRONT_FACE_COUNTER_CLOCKWISE, 0, 0, 0, 0, 1.0f };
        VkPipelineMultisampleStateCreateInfo ms = { VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, 0, 0, VK_SAMPLE_COUNT_1_BIT };
        VkPipelineColorBlendAttachmentState cba = { .colorWriteMask = 0xf }; VkPipelineColorBlendStateCreateInfo cb = { VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, 0, 0, 0, 0, 1, &cba };
        VkDynamicState dsx[3] = { VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR, VK_DYNAMIC_STATE_ATTACHMENT_FEEDBACK_LOOP_ENABLE_EXT };
        VkPipelineDynamicStateCreateInfo dy = { VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO, 0, 0, 3, dsx };
        VkGraphicsPipelineCreateInfo gi = { VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO, &rc, 0, 2, st, &vin, &ia, 0, &vp, &rs, &ms, 0, &cb, &dy, pl[k == 2 ? 1 : 0] };
        CK(vkCreateGraphicsPipelines(dev, 0, 1, &gi, 0, &pipes[k]));
    }
    /* render pass object variant */
    VkAttachmentDescription2 rad = { VK_STRUCTURE_TYPE_ATTACHMENT_DESCRIPTION_2, 0, 0, cf, VK_SAMPLE_COUNT_1_BIT, VK_ATTACHMENT_LOAD_OP_LOAD, VK_ATTACHMENT_STORE_OP_STORE, VK_ATTACHMENT_LOAD_OP_DONT_CARE, VK_ATTACHMENT_STORE_OP_DONT_CARE, VK_IMAGE_LAYOUT_GENERAL, VK_IMAGE_LAYOUT_GENERAL };
    VkAttachmentReference2 rar = { VK_STRUCTURE_TYPE_ATTACHMENT_REFERENCE_2, 0, 0, VK_IMAGE_LAYOUT_GENERAL, VK_IMAGE_ASPECT_COLOR_BIT };
    VkSubpassDescription2 sp = { VK_STRUCTURE_TYPE_SUBPASS_DESCRIPTION_2, 0, 0, VK_PIPELINE_BIND_POINT_GRAPHICS, 0, 1, &rar, 1, &rar };
    VkSubpassDependency2 sd = { VK_STRUCTURE_TYPE_SUBPASS_DEPENDENCY_2, 0, 0, 0, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT, VK_ACCESS_INPUT_ATTACHMENT_READ_BIT, VK_DEPENDENCY_BY_REGION_BIT };
    sd.srcSubpass = 0; sd.dstSubpass = 0;
    VkRenderPassCreateInfo2 rpi = { VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO_2, 0, 0, 1, &rad, 1, &sp, 1, &sd };
    VkRenderPass rp; CK(vkCreateRenderPass2(dev, &rpi, 0, &rp));
    VkFramebufferCreateInfo fbi = { VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO, 0, 0, rp, 1, &view, W, H, 1 }; VkFramebuffer fb; CK(vkCreateFramebuffer(dev, &fbi, 0, &fb));
    VkPipeline pipeRP[2];
    for (int k = 0; k < 2; k++) {
        VkPipelineShaderStageCreateInfo st[2] = { { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, 0, 0, VK_SHADER_STAGE_VERTEX_BIT, vs, "main" }, { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, 0, 0, VK_SHADER_STAGE_FRAGMENT_BIT, k == 0 ? fsNone : fsLR, "main" } };
        VkPipelineVertexInputStateCreateInfo vin = { VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO };
        VkPipelineInputAssemblyStateCreateInfo ia = { VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, 0, 0, VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
        VkPipelineViewportStateCreateInfo vp = { VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, 0, 0, 1, 0, 1, 0 };
        VkPipelineRasterizationStateCreateInfo rs = { VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, 0, 0, 0, 0, VK_POLYGON_MODE_FILL, VK_CULL_MODE_NONE, VK_FRONT_FACE_COUNTER_CLOCKWISE, 0, 0, 0, 0, 1.0f };
        VkPipelineMultisampleStateCreateInfo ms = { VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, 0, 0, VK_SAMPLE_COUNT_1_BIT };
        VkPipelineColorBlendAttachmentState cba = { .colorWriteMask = 0xf }; VkPipelineColorBlendStateCreateInfo cb = { VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, 0, 0, 0, 0, 1, &cba };
        VkDynamicState dsx[2] = { VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR };
        VkPipelineDynamicStateCreateInfo dy = { VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO, 0, 0, 2, dsx };
        VkGraphicsPipelineCreateInfo gi = { VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO, 0, 0, 2, st, &vin, &ia, 0, &vp, &rs, &ms, 0, &cb, &dy, pl[1], rp, 0 };
        CK(vkCreateGraphicsPipelines(dev, 0, 1, &gi, 0, &pipeRP[k]));
    }
    VkDescriptorPoolCreateInfo dpi3 = { VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, 0, 0, 1, 1, psz + 1 }; VkDescriptorPool dp3; CK(vkCreateDescriptorPool(dev, &dpi3, 0, &dp3));
    VkDescriptorSetAllocateInfo a5 = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, 0, dp3, 1, &dsl[1] }; VkDescriptorSet dsRP; CK(vkAllocateDescriptorSets(dev, &a5, &dsRP));
    VkDescriptorImageInfo di3 = { 0, view, VK_IMAGE_LAYOUT_GENERAL }; VkWriteDescriptorSet w3 = { VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, 0, dsRP, 0, 0, 1, types[1], &di3 }; vkUpdateDescriptorSets(dev, 1, &w3, 0, 0);
    VkCommandPool cp; VkCommandPoolCreateInfo cpi = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, 0, VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT, 0 }; CK(vkCreateCommandPool(dev, &cpi, 0, &cp));
    VkCommandBuffer cmd; VkCommandBufferAllocateInfo cai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, 0, cp, VK_COMMAND_BUFFER_LEVEL_PRIMARY, 1 }; CK(vkAllocateCommandBuffers(dev, &cai, &cmd));
    VkQueryPool qp; VkQueryPoolCreateInfo qpi = { VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO, 0, 0, VK_QUERY_TYPE_TIMESTAMP, 2 }; CK(vkCreateQueryPool(dev, &qpi, 0, &qp));
    VkFence fence; VkFenceCreateInfo fci = { VK_STRUCTURE_TYPE_FENCE_CREATE_INFO }; CK(vkCreateFence(dev, &fci, 0, &fence));

    VkImageLayout cur = VK_IMAGE_LAYOUT_UNDEFINED; /* where the image rests between passes */
    #define LAYOUT(mode) ((mode) == M_LR_HOME ? VK_IMAGE_LAYOUT_RENDERING_LOCAL_READ : (mode) == M_LOOP_GENERAL ? VK_IMAGE_LAYOUT_GENERAL : VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL)
    VkImageSubresourceRange rng = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 };
    double sums[M_COUNT][3]; memset(sums, 0, sizeof sums);
    for (int round = 0; round < 3; round++) for (int mode = 0; mode < M_COUNT; mode++) {
        VkImageLayout home = mode == M_RP ? VK_IMAGE_LAYOUT_GENERAL : LAYOUT(mode);
        int readLayoutKind = mode == M_NOREAD ? -1 : (mode == M_LR || mode == M_LR_HOME) ? 1 : 0;
        VkImageLayout readLayout = mode == M_LR || mode == M_LR_HOME ? VK_IMAGE_LAYOUT_RENDERING_LOCAL_READ : mode == M_LOOP_GENERAL ? VK_IMAGE_LAYOUT_GENERAL : VK_IMAGE_LAYOUT_ATTACHMENT_FEEDBACK_LOOP_OPTIMAL_EXT;
        double total = 0;
        for (int frame = 0; frame < FRAMES + 20; frame++) {
            CK(vkResetCommandBuffer(cmd, 0)); VkCommandBufferBeginInfo bi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, 0, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT }; CK(vkBeginCommandBuffer(cmd, &bi));
            vkCmdResetQueryPool(cmd, qp, 0, 2); vkCmdWriteTimestamp(cmd, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, qp, 0);
            VkViewport vpt = { 0, 0, W, H, 0, 1 }; VkRect2D sc = { { 0, 0 }, { W, H } };
            #define MOVE(from, to) do { if ((from) != (to)) { VkImageMemoryBarrier2 b_ = { VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2, 0, VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT, VK_ACCESS_2_MEMORY_WRITE_BIT | VK_ACCESS_2_MEMORY_READ_BIT, VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT, VK_ACCESS_2_MEMORY_WRITE_BIT | VK_ACCESS_2_MEMORY_READ_BIT, (from), (to), 0, 0, img, rng }; \
                VkDependencyInfo d_ = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, 0, 0, 0, 0, 0, 0, 1, &b_ }; vkCmdPipelineBarrier2(cmd, &d_); } } while (0)
            if (mode == M_RP) {
                MOVE(cur, VK_IMAGE_LAYOUT_GENERAL); cur = VK_IMAGE_LAYOUT_GENERAL;
                VkRenderPassBeginInfo rb = { VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO, 0, rp, fb, { { 0, 0 }, { W, H } } };
                VkSubpassBeginInfo sbi = { VK_STRUCTURE_TYPE_SUBPASS_BEGIN_INFO, 0, VK_SUBPASS_CONTENTS_INLINE };
                VkSubpassEndInfo sei = { VK_STRUCTURE_TYPE_SUBPASS_END_INFO };
                for (uint32_t p = 0; p < PASSES; p++) {
                    vkCmdBeginRenderPass2(cmd, &rb, &sbi); vkCmdSetViewport(cmd, 0, 1, &vpt); vkCmdSetScissor(cmd, 0, 1, &sc);
                    for (uint32_t d = 0; d < DRAWS; d++) {
                        if (d > 0) { VkMemoryBarrier2 mb = { VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, 0, VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT, VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_INPUT_ATTACHMENT_READ_BIT };
                            VkDependencyInfo dep = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, 0, VK_DEPENDENCY_BY_REGION_BIT, 1, &mb }; vkCmdPipelineBarrier2(cmd, &dep); }
                        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pipeRP[d > 0]);
                        if (d > 0) vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pl[1], 0, 1, &dsRP, 0, 0);
                        vkCmdDraw(cmd, 3, 1, 0, 0);
                    }
                    vkCmdEndRenderPass2(cmd, &sei);
                }
                goto done_passes;
            }
            for (uint32_t p = 0; p < PASSES; p++) {
                VkImageLayout rest = cur == VK_IMAGE_LAYOUT_UNDEFINED ? VK_IMAGE_LAYOUT_UNDEFINED : cur;
                VkImageLayout renderIn = home;                       /* layout the rendering begins in */
                if (mode == M_LOOP_PREEMPT || mode == M_LR) renderIn = readLayout;
                MOVE(rest, renderIn); rest = renderIn;
                VkRenderingAttachmentInfo ca = { VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO, 0, view, renderIn, 0, 0, 0, VK_ATTACHMENT_LOAD_OP_LOAD, VK_ATTACHMENT_STORE_OP_STORE };
                VkRenderingInfo ri = { VK_STRUCTURE_TYPE_RENDERING_INFO, 0, 0, { { 0, 0 }, { W, H } }, 1, 0, 1, &ca };
                vkCmdBeginRendering(cmd, &ri);
                vkCmdSetViewport(cmd, 0, 1, &vpt); vkCmdSetScissor(cmd, 0, 1, &sc);
                for (uint32_t d = 0; d < DRAWS; d++) {
                    int reads = mode != M_NOREAD && d > 0;      /* the first draw reads nothing: m2v finds the read at a later draw */
                    if (reads && mode == M_LOOP_INTERRUPT && d == 1) {
                        vkCmdEndRendering(cmd); MOVE(rest, readLayout); rest = readLayout; ca.imageLayout = readLayout; vkCmdBeginRendering(cmd, &ri);
                        vkCmdSetViewport(cmd, 0, 1, &vpt); vkCmdSetScissor(cmd, 0, 1, &sc);
                    }
                    if (reads) {
                        VkMemoryBarrier2 mb = { VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, 0, VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT, VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, readLayoutKind ? VK_ACCESS_2_INPUT_ATTACHMENT_READ_BIT : VK_ACCESS_2_SHADER_SAMPLED_READ_BIT };
                        VkDependencyInfo dep = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, 0, VK_DEPENDENCY_BY_REGION_BIT, 1, &mb };
                        vkCmdPipelineBarrier2(cmd, &dep);
                    }
                    int k = !reads ? 0 : readLayoutKind ? 2 : 1;
                    vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pipes[k]);
                    if (k == 1) { vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pl[0], 0, 1, mode == M_LOOP_GENERAL ? &dsGen : &ds[0], 0, 0); }
                    if (k == 2) vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pl[1], 0, 1, &ds[1], 0, 0);
                    setLoop(cmd, k == 1 ? VK_IMAGE_ASPECT_COLOR_BIT : 0);
                    vkCmdDraw(cmd, 3, 1, 0, 0);
                }
                setLoop(cmd, 0);
                vkCmdEndRendering(cmd);
                MOVE(rest, home); cur = home; (void)rest;
            }
            done_passes:
            vkCmdWriteTimestamp(cmd, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, qp, 1); CK(vkEndCommandBuffer(cmd));
            VkSubmitInfo si = { VK_STRUCTURE_TYPE_SUBMIT_INFO, 0, 0, 0, 0, 1, &cmd }; CK(vkQueueSubmit(q, 1, &si, fence)); CK(vkWaitForFences(dev, 1, &fence, 1, UINT64_MAX)); CK(vkResetFences(dev, 1, &fence));
            uint64_t t[2]; CK(vkGetQueryPoolResults(dev, qp, 0, 2, sizeof t, t, 8, VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WAIT_BIT));
            if (frame >= 20) total += (t[1] - t[0]) * period / 1e6;
        }
        sums[mode][round] = total / FRAMES;
    }
    for (int m = 0; m < M_COUNT; m++) printf("%-62s %7.2f ms/frame   (rounds %.2f %.2f %.2f)\n", MODES[m], (sums[m][0] + sums[m][1] + sums[m][2]) / 3, sums[m][0], sums[m][1], sums[m][2]);
    return 0;
}

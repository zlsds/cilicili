/*
 * This file is part of mpv.
 *
 * mpv is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2.1 of the License, or (at your option) any later version.
 *
 * mpv is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with mpv.  If not, see <http://www.gnu.org/licenses/>.
 */

#include <CoreGraphics/CoreGraphics.h>
#include <QuartzCore/CAMetalLayer.h>
#define VK_USE_PLATFORM_METAL_EXT
#include <vulkan/vulkan.h>
#include <math.h>

#include "common.h"
#include "context.h"
#include "utils.h"

struct priv {
    struct mpvk_ctx vk;
    CAMetalLayer *layer;
    int drawable_width, drawable_height;
    int surface_width, surface_height;
    bool resize_pending;
};

static void moltenvk_uninit(struct ra_ctx *ctx)
{
    struct priv *p = ctx->priv;
    ra_vk_ctx_uninit(ctx);
    mpvk_uninit(&p->vk);
}

static bool moltenvk_init(struct ra_ctx *ctx)
{
    struct priv *p = ctx->priv = talloc_zero(ctx, struct priv);
    struct mpvk_ctx *vk = &p->vk;
    int msgl = ctx->opts.probing ? MSGL_V : MSGL_ERR;

    if (ctx->vo->opts->WinID == -1) {
        MP_MSG(ctx, msgl, "WinID missing\n");
        goto fail;
    }

    if (!mpvk_init(vk, ctx, VK_EXT_METAL_SURFACE_EXTENSION_NAME))
        goto fail;

    p->layer = (__bridge CAMetalLayer *)(intptr_t)ctx->vo->opts->WinID;
    VkMetalSurfaceCreateInfoEXT info = {
         .sType = VK_STRUCTURE_TYPE_METAL_SURFACE_CREATE_INFO_EXT,
         .pLayer = p->layer,
    };

    struct ra_ctx_params params = {0};

    VkInstance inst = vk->vkinst->instance;
    VkResult res = vkCreateMetalSurfaceEXT(inst, &info, NULL, &vk->surface);
    if (res != VK_SUCCESS) {
        MP_MSG(ctx, msgl, "Failed creating MoltenVK surface\n");
        goto fail;
    }

    if (!ra_vk_ctx_init(ctx, vk, params, VK_PRESENT_MODE_FIFO_KHR))
        goto fail;

    return true;
fail:
    moltenvk_uninit(ctx);
    return false;
}

// Embedded Metal surfaces have no window-system geometry notification.
// Sample the host drawable before the VO draws and invalidate its destination
// rect in the same VO iteration. Do not reconfigure the decoded video.
static bool moltenvk_update_size(struct ra_ctx *ctx, bool *changed)
{
    struct priv *p = ctx->priv;
    const CGSize s = p->layer.drawableSize;
    *changed = false;
    const bool have_surface = p->surface_width >= 2 && p->surface_height >= 2;
    const int old_w = have_surface ? p->surface_width : ctx->vo->dwidth;
    const int old_h = have_surface ? p->surface_height : ctx->vo->dheight;
    if (!isfinite(s.width) || !isfinite(s.height) || s.width < 2 || s.height < 2 ||
        s.width > INT_MAX || s.height > INT_MAX) {
        p->resize_pending = true;
        ctx->vo->dwidth = old_w;
        ctx->vo->dheight = old_h;
        return true;
    }
    const int w = (int)s.width, h = (int)s.height;
    if (p->resize_pending || p->drawable_width != w || p->drawable_height != h) {
        const bool resized = ra_vk_ctx_resize(ctx, w, h);
        if (!resized || ctx->vo->dwidth < 2 || ctx->vo->dheight < 2) {
            // A transient unavailable surface can return true with extent 0x0.
            // Do not overwrite the last drawable/surface pair or signal resize.
            // Once a valid surface exists, keep playback on the old dimensions
            // and try this request again on the next VO pass, including reconfig.
            p->resize_pending = true;
            ctx->vo->dwidth = old_w;
            ctx->vo->dheight = old_h;
            return resized || have_surface;
        }
        p->resize_pending = false;
        p->surface_width = ctx->vo->dwidth;
        p->surface_height = ctx->vo->dheight;
        p->drawable_width = w;
        p->drawable_height = h;
        *changed = true;
    }
    // Core vo_reconfig can overwrite those dims without changing the swapchain.
    if (ctx->vo->dwidth != p->surface_width || ctx->vo->dheight != p->surface_height) {
        ctx->vo->dwidth = p->surface_width;
        ctx->vo->dheight = p->surface_height;
        *changed = true;
    }
    return true;
}

static bool moltenvk_reconfig(struct ra_ctx *ctx)
{
    bool changed;
    return moltenvk_update_size(ctx, &changed);
}

static int moltenvk_control(struct ra_ctx *ctx, int *events, int request, void *arg)
{
    if (request != VOCTRL_CHECK_EVENTS)
        return VO_NOTIMPL;
    bool changed;
    if (!moltenvk_update_size(ctx, &changed))
        return VO_ERROR;
    if (changed)
        *events |= VO_EVENT_RESIZE | VO_EVENT_EXPOSE;
    return VO_TRUE;
}

const struct ra_ctx_fns ra_ctx_vulkan_moltenvk = {
    .type           = "vulkan",
    .name           = "moltenvk",
    .reconfig       = moltenvk_reconfig,
    .control        = moltenvk_control,
    .init           = moltenvk_init,
    .uninit         = moltenvk_uninit,
};

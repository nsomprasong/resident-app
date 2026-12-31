import {
  apiErrorResponse,
  isRecord,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { authorizeCurrentUser } from "@/lib/auth/authorization-server";
import { createClient } from "@/lib/supabase/server";
import { prisma } from "@/lib/prisma";
import {
  foodSetItemInclude,
  isUuid,
  parseTourGroupFoodSetInput,
  serializeTourGroupFoodSet,
} from "@/lib/settings/food-sets";
import { NextRequest, NextResponse } from "next/server";

type RouteContext = {
  params: Promise<{ tourGroupId: string }>;
};

const tourGroupFoodSetInclude = {
  items: {
    include: foodSetItemInclude,
    orderBy: [{ createdAt: "asc" as const }],
  },
};

export async function GET(_request: NextRequest, context: RouteContext) {
  try {
    const { tourGroupId } = await context.params;
    if (!isUuid(tourGroupId)) {
      return apiErrorResponse("ไม่พบกรุ๊ปทัวร์", 404, "NOT_FOUND");
    }

    const tourGroup = await prisma.tourGroup.findUnique({
      where: { id: tourGroupId },
      select: { id: true },
    });
    if (!tourGroup) {
      return apiErrorResponse("ไม่พบกรุ๊ปทัวร์", 404, "NOT_FOUND");
    }

    const foodSet = await prisma.tourGroupFoodSet.findUnique({
      where: { tourGroupId },
      include: tourGroupFoodSetInclude,
    });

    return NextResponse.json(foodSet ? serializeTourGroupFoodSet(foodSet) : null);
  } catch (error) {
    console.error("GET /api/tour-groups/[tourGroupId]/food-set failed", error);
    return apiErrorResponse(
      "ไม่สามารถโหลดชุดอาหารของกรุ๊ปได้",
      500,
      "INTERNAL_ERROR",
    );
  }
}

export async function PUT(request: NextRequest, context: RouteContext) {
  try {
    const { tourGroupId } = await context.params;
    if (!isUuid(tourGroupId)) {
      return apiErrorResponse("ไม่พบกรุ๊ปทัวร์", 404, "NOT_FOUND");
    }

    const authorization = await authorizeCurrentUser("order.write");
    if (authorization.status === "unauthenticated") return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    if (authorization.status !== "authorized" || authorization.currentUser.employee?.mustResetPassword) {
      return apiErrorResponse("ไม่มีสิทธิ์จัดการชุดอาหาร", 403, "FORBIDDEN");
    }
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const validated = parseTourGroupFoodSetInput(parsed.body);
    if (!validated.ok) {
      return validationErrorResponse(
        "กรุณาตรวจสอบข้อมูลชุดอาหารของกรุ๊ป",
        validated.issues,
      );
    }

    const { name, sourceFoodSetId, items } = validated.data;
    const supabase = await createClient();
    const { data, error } = await supabase.rpc("resident_change_tour_group_food_set", {
      p_group_id: tourGroupId, p_clear: false, p_name: name, p_source_id: sourceFoodSetId, p_items: items,
    });
    if (error?.code === "42501") return apiErrorResponse("ไม่มีสิทธิ์จัดการชุดอาหาร", 403, "FORBIDDEN");
    if (error?.code === "P0002") return apiErrorResponse("ไม่พบกรุ๊ปทัวร์", 404, "NOT_FOUND");
    if (error?.code === "22023" || error?.code === "22P02" || error?.code === "22003") {
      const messages: Record<string, string> = { SOURCE_NOT_FOUND: "ไม่พบชุดอาหารต้นทาง", PRODUCT_UNAVAILABLE: "พบสินค้าที่ไม่พร้อมใช้", DUPLICATE_PRODUCT: "สินค้าซ้ำในชุด", SET_CHANGED: "ชุดอาหารถูกเปลี่ยนแปลง กรุณาโหลดข้อมูลใหม่" };
      return apiErrorResponse(messages[error.message] ?? "ข้อมูลชุดอาหารไม่ถูกต้อง", error.message === "SET_CHANGED" ? 409 : 400, messages[error.message] ? error.message : "INVALID_INPUT");
    }
    if (error || !isRecord(data) || typeof data.id !== "string") {
      console.error("Group food set RPC failed", error?.code);
      return apiErrorResponse("ไม่สามารถยืนยันการบันทึกชุดอาหาร กรุณาโหลดข้อมูลใหม่", 500, "INTERNAL_ERROR");
    }
    const foodSet = await prisma.tourGroupFoodSet.findUnique({ where: { tourGroupId }, include: tourGroupFoodSetInclude });
    if (!foodSet || foodSet.id !== data.id) return apiErrorResponse("ชุดอาหารถูกเปลี่ยนแปลง กรุณาโหลดข้อมูลใหม่", 409, "SET_CHANGED");
    return NextResponse.json(serializeTourGroupFoodSet(foodSet));
  } catch (error) {
    console.error("PUT /api/tour-groups/[tourGroupId]/food-set failed", error);
    return apiErrorResponse(
      "บันทึกชุดอาหารของกรุ๊ปไม่สำเร็จ",
      500,
      "INTERNAL_ERROR",
    );
  }
}

export async function DELETE(_request: NextRequest, context: RouteContext) {
  try {
    const { tourGroupId } = await context.params;
    if (!isUuid(tourGroupId)) {
      return apiErrorResponse("ไม่พบกรุ๊ปทัวร์", 404, "NOT_FOUND");
    }

    const authorization = await authorizeCurrentUser("order.write");
    if (authorization.status === "unauthenticated") return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    if (authorization.status !== "authorized" || authorization.currentUser.employee?.mustResetPassword) {
      return apiErrorResponse("ไม่มีสิทธิ์จัดการชุดอาหาร", 403, "FORBIDDEN");
    }
    const supabase = await createClient();
    const { data, error } = await supabase.rpc("resident_change_tour_group_food_set", {
      p_group_id: tourGroupId, p_clear: true, p_name: null, p_source_id: null, p_items: null,
    });
    if (error?.code === "42501") return apiErrorResponse("ไม่มีสิทธิ์จัดการชุดอาหาร", 403, "FORBIDDEN");
    if (error?.code === "P0002") return apiErrorResponse("ไม่พบกรุ๊ปทัวร์", 404, "NOT_FOUND");
    if (error?.code === "22023") return apiErrorResponse("ชุดอาหารถูกเปลี่ยนแปลง กรุณาโหลดข้อมูลใหม่", 409, "SET_CHANGED");
    if (error || !isRecord(data) || data.ok !== true) {
      console.error("Group food set clear RPC failed", error?.code);
      return apiErrorResponse("ไม่สามารถยืนยันการล้างชุดอาหาร กรุณาโหลดข้อมูลใหม่", 500, "INTERNAL_ERROR");
    }
    return NextResponse.json({ ok: true });
  } catch (error) {
    console.error(
      "DELETE /api/tour-groups/[tourGroupId]/food-set failed",
      error,
    );
    return apiErrorResponse(
      "ล้างชุดอาหารของกรุ๊ปไม่สำเร็จ",
      500,
      "INTERNAL_ERROR",
    );
  }
}

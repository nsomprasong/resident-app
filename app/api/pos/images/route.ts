import { uploadCatalogImage } from "@/lib/media/cloudflare-image-upload";
import { NextRequest } from "next/server";

export async function POST(request: NextRequest) {
  return uploadCatalogImage(request, "pos-product-images");
}

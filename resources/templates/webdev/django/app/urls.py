from django.http import HttpResponse, JsonResponse
from django.urls import path

def root(_request):
    return JsonResponse({"service": "kikko-django", "status": "ok"})

def healthz(_request):
    return HttpResponse("ok", content_type="text/plain")

urlpatterns = [
    path("", root),
    path("healthz", healthz),
]

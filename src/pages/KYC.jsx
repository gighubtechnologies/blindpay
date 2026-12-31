import { useCallback, useEffect, useState } from "react";
import { supabase } from "@/lib/supabaseClient";
import { useAuth } from "@/lib/AuthContext";
import {
  Shield, CheckCircle, XCircle, Eye,
  ChevronDown, ChevronUp
} from "lucide-react";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import {
  Dialog, DialogContent, DialogHeader, DialogTitle, DialogFooter
} from "@/components/ui/dialog";
import { Textarea } from "@/components/ui/textarea";
import KycBadge from "../components/KycBadge";
import DownloadReportButton from "../components/DownloadReportButton";
import { toast } from "sonner";

const EMPTY_FORM = {
  full_name: "",
  id_type: "national_id",
  id_number: "",
  date_of_birth: "",
  nationality: "",
  address: "",
  document_front_path: "",
  document_back_path: "",
  selfie_path: "",
};

const FILE_FIELDS = [
  { field: "document_front_path", label: "Front of ID", required: true },
  { field: "document_back_path", label: "Back of ID", required: false },
  { field: "selfie_path", label: "Selfie", required: false },
];

const MAX_FILE_SIZE = 10 * 1024 * 1024;
const ALLOWED_TYPES = ["image/jpeg", "image/png", "application/pdf"];

export default function KYC() {
  const { user, role } = useAuth();
  const isAdmin = role === "admin";

  const [submissions, setSubmissions] = useState([]);
  const [loading, setLoading] = useState(true);
  const [showForm, setShowForm] = useState(false);
  const [reviewId, setReviewId] = useState(null);
  const [expanded, setExpanded] = useState(null);
  const [saving, setSaving] = useState(false);
  const [uploading, setUploading] = useState({});
  const [signedFiles, setSignedFiles] = useState({});
  const [adminNotes, setAdminNotes] = useState("");
  const [form, setForm] = useState(EMPTY_FORM);

  const load = useCallback(async () => {
    setLoading(true);

    const { data, error } = await supabase
      .from("kyc_submissions")
      .select("*")
      .order("created_date", { ascending: false })
      .limit(100);

    if (error) {
      toast.error("Could not load KYC submissions");
      setSubmissions([]);
    } else {
      setSubmissions(data || []);
    }

    setLoading(false);
  }, []);

  useEffect(() => {
    load();
  }, [load]);

  async function uploadFile(file, field) {
    if (!user?.id) {
      toast.error("Please sign in before uploading documents");
      return;
    }

    if (!ALLOWED_TYPES.includes(file.type)) {
      toast.error("Only JPG, PNG, and PDF files are allowed");
      return;
    }

    if (file.size > MAX_FILE_SIZE) {
      toast.error("Each file must be 10 MB or smaller");
      return;
    }

    setUploading(previous => ({ ...previous, [field]: true }));

    try {
      const safeName = file.name
        .replace(/[^a-zA-Z0-9._-]/g, "_")
        .slice(-100);

      const filePath = `${user.id}/${crypto.randomUUID()}_${safeName}`;

      const { error } = await supabase.storage
        .from("kyc")
        .upload(filePath, file, {
          contentType: file.type,
          upsert: false,
        });

      if (error) throw error;

      setForm(previous => ({ ...previous, [field]: filePath }));
      toast.success("Document uploaded securely");
    } catch (error) {
      console.error("KYC upload failed:", error);
      toast.error(error.message || "Document upload failed");
    } finally {
      setUploading(previous => ({ ...previous, [field]: false }));
    }
  }

  async function submitKyc(event) {
    event.preventDefault();

    if (!user?.id || !user?.email) {
      toast.error("Your account information could not be verified");
      return;
    }

    if (
      !form.full_name.trim() ||
      !form.id_number.trim() ||
      !form.date_of_birth ||
      !form.document_front_path
    ) {
      toast.error("Complete the required fields and upload the front of your ID");
      return;
    }

    setSaving(true);

    const submission = {
      user_id: user.id,
      user_email: user.email,
      full_name: form.full_name.trim(),
      id_type: form.id_type,
      id_number: form.id_number.trim(),
      date_of_birth: form.date_of_birth,
      nationality: form.nationality.trim() || null,
      address: form.address.trim() || null,
      document_front_path: form.document_front_path,
      document_back_path: form.document_back_path || null,
      selfie_path: form.selfie_path || null,
    };

    const { error } = await supabase
      .from("kyc_submissions")
      .insert([submission]);

    setSaving(false);

    if (error) {
      console.error("KYC submission failed:", error);
      toast.error(error.message || "KYC submission failed");
      return;
    }

    toast.success("Your KYC documents have been submitted");
    setShowForm(false);
    setForm(EMPTY_FORM);
    await load();
  }

  async function toggleExpanded(submission) {
    if (expanded === submission.id) {
      setExpanded(null);
      return;
    }

    setExpanded(submission.id);

    const paths = FILE_FIELDS
      .map(item => ({
        label: item.label,
        path: submission[item.field],
      }))
      .filter(item => item.path);

    const results = await Promise.all(
      paths.map(async item => {
        const { data, error } = await supabase.storage
          .from("kyc")
          .createSignedUrl(item.path, 300);

        if (error) {
          console.error("Could not create KYC document link:", error);
          return { label: item.label, url: null };
        }

        return { label: item.label, url: data.signedUrl };
      })
    );

    setSignedFiles(previous => ({
      ...previous,
      [submission.id]: results,
    }));
  }

  async function updateStatus(id, status) {
    if (role !== "admin" || !user?.id) {
      toast.error("Only administrators can review KYC submissions");
      return;
    }

    if (!["verified", "rejected"].includes(status)) {
      toast.error("Invalid KYC review status");
      return;
    }

    setSaving(true);

    const { error } = await supabase
      .from("kyc_submissions")
      .update({
        status,
        verified_at: status === "verified" ? new Date().toISOString() : null,
        rejection_reason: status === "rejected" ? (adminNotes.trim() || "Please contact support for further guidance.") : null,
        admin_notes: adminNotes.trim() || null,
      })
      .eq("id", id);

    setSaving(false);

    if (error) {
      console.error("KYC review update failed:", error);
      toast.error(error.message || "KYC review update failed");
      return;
    }

    toast.success(`KYC ${status.replace("_", " ")}`);
    setReviewId(null);
    setAdminNotes("");
    await load();
  }

  const reviewSub = submissions.find(item => item.id === reviewId);
  const latestSubmission = submissions[0];
  const canSubmit = !isAdmin &&
    (!latestSubmission || latestSubmission.status === "rejected");

  const stats = {
    total: submissions.length,
    verified: submissions.filter(item => item.status === "verified").length,
    pending: submissions.filter(item =>
      ["pending", "under_review"].includes(item.status)
    ).length,
    rejected: submissions.filter(item => item.status === "rejected").length,
  };

  return (
    <div className="space-y-7">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div>
          <h1 className="text-2xl font-bold">KYC Verification</h1>
          <p className="text-sm text-muted-foreground mt-1">
            {isAdmin
              ? "Review customer identity verification submissions."
              : "Submit your identity documents to verify your account."}
          </p>
        </div>

        <div className="flex items-center gap-2">
          {isAdmin && (
            <DownloadReportButton type="kyc" data={submissions} />
          )}
          {canSubmit && (
            <Button onClick={() => setShowForm(true)}>
              <Shield className="w-4 h-4 mr-2" />
              Submit KYC
            </Button>
          )}
        </div>
      </div>

      {isAdmin ? (
        <div className="grid grid-cols-2 lg:grid-cols-4 gap-4">
          {Object.entries(stats).map(([key, value]) => (
            <div key={key} className="p-4 border rounded-xl">
              <p className="text-xs text-muted-foreground capitalize">{key}</p>
              <p className="text-xl font-bold">{value}</p>
            </div>
          ))}
        </div>
      ) : latestSubmission ? (
        <div className="border rounded-xl p-4 space-y-2">
          <p className="font-semibold">Your latest verification</p>
          <KycBadge status={latestSubmission.status} />
          <p className="text-sm text-muted-foreground">
            Submitted: {new Date(latestSubmission.created_date).toLocaleString()}
          </p>
          {latestSubmission.rejection_reason && (
            <p className="text-sm text-red-500">
              Reason: {latestSubmission.rejection_reason}
            </p>
          )}
          {latestSubmission.status === "verified" && (
            <p className="text-sm text-emerald-600">
              Your identity has been verified.
            </p>
          )}
          {latestSubmission.status === "under_review" && (
            <p className="text-sm text-muted-foreground">
              Your documents are being reviewed.
            </p>
          )}
        </div>
      ) : (
        <div className="border rounded-xl p-5 space-y-2">
          <KycBadge status="none" />
          <p className="text-sm text-muted-foreground">
            You have not submitted your identity documents yet.
          </p>
        </div>
      )}

      {loading ? (
        <div className="text-center py-8 text-muted-foreground">
          Loading KYC submissions...
        </div>
      ) : submissions.length === 0 ? (
        <div className="border rounded-xl p-8 text-center text-muted-foreground">
          No KYC submissions found.
        </div>
      ) : (
        <div className="space-y-3">
          {submissions.map(submission => (
            <div key={submission.id} className="border rounded-xl p-4">
              <div
                className="flex flex-wrap items-center justify-between gap-3 cursor-pointer"
                onClick={() => toggleExpanded(submission)}
              >
                <div className="space-y-1">
                  <p className="font-semibold">{submission.full_name}</p>
                  <p className="text-xs text-muted-foreground">
                    {isAdmin ? submission.user_email : submission.id_type}
                  </p>
                  <KycBadge status={submission.status} />
                </div>

                <div className="flex items-center gap-2">
                  {isAdmin &&
                    ["pending", "under_review"].includes(submission.status) && (
                      <Button
                        size="sm"
                        onClick={event => {
                          event.stopPropagation();
                          setReviewId(submission.id);
                        }}
                      >
                        Review
                      </Button>
                    )}
                  {expanded === submission.id
                    ? <ChevronUp />
                    : <ChevronDown />}
                </div>
              </div>

              {expanded === submission.id && (
                <div className="mt-4 pt-3 border-t space-y-2 text-sm">
                  <p>Email: {submission.user_email}</p>
                  <p>Full name: {submission.full_name}</p>
                  <p>ID type: {submission.id_type}</p>
                  <p>ID number: {submission.id_number}</p>
                  <p>Date of birth: {submission.date_of_birth}</p>
                  <p>Nationality: {submission.nationality || "Not provided"}</p>
                  <p>Address: {submission.address || "Not provided"}</p>

                  <div className="pt-2 space-y-2">
                    <p className="font-semibold">Uploaded documents</p>
                    {(signedFiles[submission.id] || []).map(file => (
                      <div key={file.label}>
                        {file.url ? (
                          <a
                            href={file.url}
                            target="_blank"
                            rel="noopener noreferrer"
                            className="text-primary text-xs inline-flex items-center gap-2"
                          >
                            <Eye className="w-3 h-3" />
                            View {file.label}
                          </a>
                        ) : (
                          <p className="text-xs text-muted-foreground">
                            {file.label}: Unable to create secure link
                          </p>
                        )}
                      </div>
                    ))}
                    {!(signedFiles[submission.id] || []).length && (
                      <p className="text-xs text-muted-foreground">
                        {FILE_FIELDS.some(item => submission[item.field])
                          ? "Preparing secure document links..."
                          : "No documents attached."}
                      </p>
                    )}
                  </div>
                </div>
              )}
            </div>
          ))}
        </div>
      )}

      <Dialog open={showForm} onOpenChange={setShowForm}>
        <DialogContent className="max-h-[90vh] overflow-y-auto sm:max-w-xl">
          <DialogHeader>
            <DialogTitle>Submit identity verification</DialogTitle>
          </DialogHeader>

          <form onSubmit={submitKyc} className="space-y-4">
            <div className="space-y-2">
              <Label htmlFor="kyc-full-name">Full legal name *</Label>
              <Input
                id="kyc-full-name"
                value={form.full_name}
                onChange={event => setForm(previous => ({
                  ...previous, full_name: event.target.value
                }))}
                required
              />
            </div>

            <div className="space-y-2">
              <Label htmlFor="kyc-id-type">Identification type *</Label>
              <select
                id="kyc-id-type"
                value={form.id_type}
                onChange={event => setForm(previous => ({
                  ...previous, id_type: event.target.value
                }))}
                className="w-full h-10 rounded-md border border-input bg-background px-3 text-sm"
                required
              >
                <option value="national_id">National ID</option>
                <option value="passport">Passport</option>
                <option value="driving_permit">Driving permit</option>
                <option value="other">Other</option>
              </select>
            </div>

            <div className="space-y-2">
              <Label htmlFor="kyc-id-number">ID number *</Label>
              <Input
                id="kyc-id-number"
                value={form.id_number}
                onChange={event => setForm(previous => ({
                  ...previous, id_number: event.target.value
                }))}
                required
              />
            </div>

            <div className="space-y-2">
              <Label htmlFor="kyc-dob">Date of birth *</Label>
              <Input
                id="kyc-dob"
                type="date"
                value={form.date_of_birth}
                onChange={event => setForm(previous => ({
                  ...previous, date_of_birth: event.target.value
                }))}
                required
              />
            </div>

            <div className="space-y-2">
              <Label htmlFor="kyc-nationality">Nationality</Label>
              <Input
                id="kyc-nationality"
                value={form.nationality}
                onChange={event => setForm(previous => ({
                  ...previous, nationality: event.target.value
                }))}
              />
            </div>

            <div className="space-y-2">
              <Label htmlFor="kyc-address">Residential address</Label>
              <Textarea
                id="kyc-address"
                value={form.address}
                onChange={event => setForm(previous => ({
                  ...previous, address: event.target.value
                }))}
              />
            </div>

            {FILE_FIELDS.map(item => (
              <div key={item.field} className="space-y-2">
                <Label htmlFor={item.field}>
                  {item.label}{item.required ? " *" : ""}
                </Label>
                <Input
                  id={item.field}
                  type="file"
                  accept=".jpg,.jpeg,.png,.pdf"
                  disabled={uploading[item.field]}
                  onChange={event => {
                    const file = event.target.files?.[0];
                    if (file) uploadFile(file, item.field);
                    event.target.value = "";
                  }}
                />
                <p className="text-xs text-muted-foreground">
                  {uploading[item.field]
                    ? "Uploading..."
                    : form[item.field]
                      ? "Document uploaded"
                      : "JPG, PNG, or PDF. Maximum 10 MB."}
                </p>
              </div>
            ))}

            <DialogFooter>
              <Button
                type="button"
                variant="outline"
                onClick={() => setShowForm(false)}
              >
                Cancel
              </Button>
              <Button
                type="submit"
                disabled={
                  saving ||
                  Object.values(uploading).some(Boolean) ||
                  !form.document_front_path
                }
              >
                <Upload className="w-4 h-4 mr-2" />
                {saving ? "Submitting..." : "Submit documents"}
              </Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>

      <Dialog
        open={!!reviewId}
        onOpenChange={open => {
          if (!open) {
            setReviewId(null);
            setAdminNotes("");
          }
        }}
      >
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Review KYC submission</DialogTitle>
          </DialogHeader>

          {reviewSub && (
            <div className="space-y-3">
              <p className="font-semibold">{reviewSub.full_name}</p>
              <p className="text-sm text-muted-foreground">
                {reviewSub.user_email}
              </p>

              <Textarea
                placeholder="Admin notes or rejection reason"
                value={adminNotes}
                onChange={event => setAdminNotes(event.target.value)}
              />

              <div className="flex flex-wrap gap-2">
                <Button
                  variant="destructive"
                  disabled={saving}
                  onClick={() => updateStatus(reviewId, "rejected")}
                >
                  <XCircle className="w-4 h-4 mr-2" />
                  Reject
                </Button>
                <Button
                  disabled={saving}
                  onClick={() => updateStatus(reviewId, "verified")}
                >
                  <CheckCircle className="w-4 h-4 mr-2" />
                  Verify
                </Button>
              </div>
            </div>
          )}
        </DialogContent>
      </Dialog>
    </div>
  );
}

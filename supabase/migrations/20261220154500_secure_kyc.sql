BEGIN;

-- 1. Create the KYC submissions table.
CREATE TABLE public.kyc_submissions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE RESTRICT,
    user_email text NOT NULL,
    full_name text NOT NULL,
    id_type text NOT NULL DEFAULT 'national_id',
    id_number text NOT NULL,
    date_of_birth date,
    nationality text,
    address text,

    -- Private storage paths, never public URLs.
    document_front_path text,
    document_back_path text,
    selfie_path text,

    status text NOT NULL DEFAULT 'pending',
    verified_at timestamptz,
    rejection_reason text,
    risk_level text NOT NULL DEFAULT 'low',
    auto_check_passed boolean,
    admin_notes text,

    created_date timestamptz NOT NULL DEFAULT now(),
    updated_date timestamptz NOT NULL DEFAULT now(),

    CONSTRAINT kyc_status_check
        CHECK (status IN ('pending', 'under_review', 'verified', 'rejected')),

    CONSTRAINT kyc_risk_level_check
        CHECK (risk_level IN ('low', 'medium', 'high'))
);

CREATE INDEX kyc_user_id_idx
    ON public.kyc_submissions(user_id);

CREATE INDEX kyc_status_created_idx
    ON public.kyc_submissions(status, created_date DESC);

-- 2. Enable row-level security.
ALTER TABLE public.kyc_submissions ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.kyc_submissions
    FROM PUBLIC, anon, authenticated;

GRANT SELECT ON TABLE public.kyc_submissions
    TO authenticated;

GRANT INSERT (
    user_id,
    user_email,
    full_name,
    id_type,
    id_number,
    date_of_birth,
    nationality,
    address,
    document_front_path,
    document_back_path,
    selfie_path
) ON TABLE public.kyc_submissions TO authenticated;

-- Administrators can update only review-related columns.
GRANT UPDATE (
    status,
    verified_at,
    rejection_reason,
    risk_level,
    auto_check_passed,
    admin_notes
) ON TABLE public.kyc_submissions TO authenticated;

-- 3. Customer and administrator access policies.
CREATE POLICY kyc_customer_read_own
ON public.kyc_submissions
FOR SELECT
TO authenticated
USING (user_id = (SELECT auth.uid()));

CREATE POLICY kyc_admin_read_all
ON public.kyc_submissions
FOR SELECT
TO authenticated
USING (public.is_admin());

CREATE POLICY kyc_customer_insert_own
ON public.kyc_submissions
FOR INSERT
TO authenticated
WITH CHECK (
    user_id = (SELECT auth.uid())
    AND user_email = (SELECT auth.jwt() ->> 'email')
    AND status = 'pending'
);

CREATE POLICY kyc_admin_update
ON public.kyc_submissions
FOR UPDATE
TO authenticated
USING (public.is_admin())
WITH CHECK (public.is_admin());

-- 4. Maintain updated_date automatically.
CREATE OR REPLACE FUNCTION public.kyc_set_updated_date()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
    NEW.updated_date = now();
    RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.kyc_set_updated_date() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.kyc_set_updated_date() FROM anon;
REVOKE ALL ON FUNCTION public.kyc_set_updated_date() FROM authenticated;

CREATE TRIGGER kyc_updated_date_trigger
BEFORE UPDATE ON public.kyc_submissions
FOR EACH ROW
EXECUTE FUNCTION public.kyc_set_updated_date();

-- 5. Create or enforce a private KYC storage bucket.
INSERT INTO storage.buckets (
    id,
    name,
    public,
    file_size_limit,
    allowed_mime_types
)
VALUES (
    'kyc',
    'kyc',
    false,
    10485760,
    ARRAY['image/jpeg', 'image/png', 'application/pdf']
)
ON CONFLICT (id)
DO UPDATE SET
    public = false,
    file_size_limit = 10485760,
    allowed_mime_types = ARRAY[
        'image/jpeg',
        'image/png',
        'application/pdf'
    ];

-- 6. Authenticated users may upload only into their own folder.
CREATE POLICY kyc_upload_own_folder
ON storage.objects
FOR INSERT
TO authenticated
WITH CHECK (
    bucket_id = 'kyc'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
);

-- Customers can read their own documents; administrators can read all.
CREATE POLICY kyc_read_own_or_admin
ON storage.objects
FOR SELECT
TO authenticated
USING (
    bucket_id = 'kyc'
    AND (
        (storage.foldername(name))[1] = (SELECT auth.uid())::text
        OR public.is_admin()
    )
);



COMMIT;
Exit

X

